package dev.kimi.pocketvm;
import android.app.Activity; import android.os.Bundle; import android.os.Build;
import android.system.Os; import android.view.Gravity;
import android.widget.Button; import android.widget.EditText; import android.widget.LinearLayout;
import android.widget.ScrollView; import android.widget.TextView;
import java.io.*; import java.net.HttpURLConnection; import java.net.URL;
import java.nio.charset.StandardCharsets; import java.security.MessageDigest;
import java.util.zip.GZIPInputStream;

public class MainActivity extends Activity {
  static final String ALPINE_VER = "3.22.8";
  static final String ALPINE_FILE = "alpine-minirootfs-" + ALPINE_VER + "-aarch64.tar.gz";
  static final String ALPINE_URL = "https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/aarch64/" + ALPINE_FILE;
  static final String ALPINE_SHA256 = "36091efacd083c1cf5a8c837272530bff4fc72db1fbfdef559f52de0d890bca4";
  static final long ALPINE_SIZE = 3971704L;

  private TextView console; private ScrollView scroll; private EditText input;
  private Button installBtn, bootBtn, stopBtn;
  private Process guest; private BufferedWriter guestIn;
  private File rootfs, filesDir, logFile;

  protected void onCreate(Bundle b) { super.onCreate(b);
    filesDir = getFilesDir(); rootfs = new File(filesDir, "rootfs");
    logFile = new File(filesDir, "pocketvm.log");
    LinearLayout root = new LinearLayout(this); root.setOrientation(LinearLayout.VERTICAL);
    TextView title = new TextView(this);
    title.setText("PocketVM — Alpine Linux " + ALPINE_VER + " (aarch64) guest\n"
      + "Real Alpine minirootfs + real busybox sh under PRoot (ptrace path translation, host kernel).\n"
      + "Download: " + ALPINE_SIZE + " bytes from dl-cdn.alpinelinux.org, SHA256 pinned.\n"
      + "Rootfs: " + rootfs.getAbsolutePath() + "\nLog: " + logFile.getAbsolutePath());
    root.addView(title);
    LinearLayout row1 = new LinearLayout(this);
    installBtn = btn(row1, "Download + install Alpine", v -> install());
    bootBtn = btn(row1, "Boot shell", v -> boot());
    stopBtn = btn(row1, "Stop", v -> stopGuest());
    btn(row1, "Ctrl-C", v -> ctrlC());
    root.addView(row1);
    LinearLayout row2 = new LinearLayout(this);
    btn(row2, "cat /etc/os-release", v -> send("cat /etc/os-release"));
    btn(row2, "uname -a", v -> send("uname -a"));
    btn(row2, "ls /", v -> send("ls /"));
    btn(row2, "apk --version", v -> send("apk --version"));
    btn(row2, "Reset rootfs", v -> resetRootfs());
    root.addView(row2);
    console = new TextView(this); console.setTextIsSelectable(true);
    console.setTypeface(android.graphics.Typeface.MONOSPACE); console.setTextSize(12);
    scroll = new ScrollView(this); scroll.addView(console);
    root.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1f));
    LinearLayout row3 = new LinearLayout(this);
    input = new EditText(this); input.setHint("type guest command, e.g. ls /");
    input.setSingleLine(true);
    row3.addView(input, new LinearLayout.LayoutParams(0, -2, 1f));
    btn(row3, "Send", v -> { send(input.getText().toString()); input.setText(""); });
    root.addView(row3);
    setContentView(root);
    print(statusLine());
    if (installed()) print("Alpine rootfs installed. Tap Boot shell.\n");
    else print("Not installed yet. Tap Download + install Alpine (" + ALPINE_SIZE + " bytes).\n");
  }
  private Button btn(LinearLayout parent, String text, android.view.View.OnClickListener l) {
    Button b = new Button(this); b.setText(text); b.setOnClickListener(l); parent.addView(b); return b;
  }
  private boolean installed() { return new File(rootfs, "bin/busybox").exists()
      && new File(rootfs, "etc/os-release").exists(); }
  private String statusLine() {
    StringBuilder s = new StringBuilder();
    s.append("device=").append(Build.MODEL).append(" android=").append(Build.VERSION.RELEASE)
     .append(" abi=").append(Build.SUPPORTED_ABIS[0]).append("\n");
    File nl = new File(getApplicationInfo().nativeLibraryDir);
    for (String n : new String[]{"libproot.so","libprootloader.so","libtalloc.so","libandroidshmem.so","libpocketvm_kernel.so"}) {
      File f = new File(nl, n); s.append(n).append(f.exists() ? " " + f.length() + "B" : " MISSING").append("\n");
    }
    return s.toString();
  }
  private void print(String s) {
    runOnUiThread(() -> { console.append(s); scroll.post(() -> scroll.fullScroll(ScrollView.FOCUS_DOWN)); });
    try (FileWriter w = new FileWriter(logFile, true)) { w.write(s); } catch (IOException ignored) {}
  }
  // ---- install: download (resumable, visible partial) + sha256 + extract ----
  private void install() {
    if (installed()) { print("Already installed at " + rootfs + " (Reset rootfs to reinstall).\n"); return; }
    installBtn.setEnabled(false);
    new Thread(() -> {
      try {
        File partial = new File(filesDir, ALPINE_FILE + ".partial");
        File tarball = new File(filesDir, ALPINE_FILE);
        if (!tarball.exists() || !ALPINE_SHA256.equals(sha256(tarball))) download(partial, tarball);
        else print("Tarball already downloaded + SHA256 OK, skipping download.\n");
        print("Extracting rootfs...\n");
        File tmp = new File(filesDir, "rootfs.tmp"); deleteTree(tmp); tmp.mkdirs();
        extractTarGz(tarball, tmp);
        configureRootfs(tmp);
        deleteTree(rootfs);
        if (!tmp.renameTo(rootfs)) throw new IOException("rename rootfs.tmp -> rootfs failed");
        print("Installed Alpine " + ALPINE_VER + " at " + rootfs + " (" + treeSize(rootfs) + " bytes).\nTap Boot shell.\n");
      } catch (Throwable e) { print("INSTALL FAILED: " + e + "\nPartial file kept for resume: "
          + new File(filesDir, ALPINE_FILE + ".partial") + "\n"); }
      runOnUiThread(() -> installBtn.setEnabled(true));
    }).start();
  }
  private void download(File partial, File tarball) throws Exception {
    long have = partial.exists() ? partial.length() : 0;
    if (have > ALPINE_SIZE) { partial.delete(); have = 0; }
    HttpURLConnection c = (HttpURLConnection) new URL(ALPINE_URL).openConnection();
    c.setConnectTimeout(30000); c.setReadTimeout(60000);
    if (have > 0) c.setRequestProperty("Range", "bytes=" + have + "-");
    int code = c.getResponseCode();
    boolean append = have > 0 && code == 206;
    if (!append) have = 0;
    if (code != 200 && code != 206) throw new IOException("HTTP " + code + " from " + ALPINE_URL);
    print("Downloading " + ALPINE_URL + "\nresume from " + have + " / " + ALPINE_SIZE + " bytes -> " + partial + "\n");
    try (InputStream in = new BufferedInputStream(c.getInputStream());
         OutputStream out = new BufferedOutputStream(new FileOutputStream(partial, append))) {
      byte[] buf = new byte[65536]; long done = have; long lastPrint = 0; int n;
      while ((n = in.read(buf)) > 0) { out.write(buf, 0, n); done += n;
        if (done - lastPrint >= 262144 || done == ALPINE_SIZE) { lastPrint = done;
          print("  " + done + " / " + ALPINE_SIZE + " bytes (" + (done * 100 / ALPINE_SIZE) + "%)\n"); } }
    }
    if (partial.length() != ALPINE_SIZE) throw new IOException("size mismatch: " + partial.length() + " != " + ALPINE_SIZE);
    String sha = sha256(partial);
    print("SHA256 " + sha + "\n");
    if (!ALPINE_SHA256.equals(sha)) { partial.delete(); throw new IOException("SHA256 mismatch, deleted partial"); }
    if (tarball.exists()) tarball.delete();
    if (!partial.renameTo(tarball)) throw new IOException("rename partial failed");
    print("Download verified.\n");
  }
  private String sha256(File f) throws Exception {
    MessageDigest md = MessageDigest.getInstance("SHA-256");
    try (InputStream in = new BufferedInputStream(new FileInputStream(f))) {
      byte[] buf = new byte[65536]; int n; while ((n = in.read(buf)) > 0) md.update(buf, 0, n); }
    StringBuilder s = new StringBuilder();
    for (byte x : md.digest()) s.append(String.format("%02x", x));
    return s.toString();
  }
  private void extractTarGz(File tarball, File dest) throws Exception {
    int files = 0;
    try (InputStream in = new BufferedInputStream(new GZIPInputStream(new FileInputStream(tarball)))) {
      byte[] header = new byte[512]; String longName = null;
      while (readFully(in, header)) {
        if (isZero(header)) break;
        String name = str(header, 0, 100); String prefix = str(header, 345, 155);
        if (!prefix.isEmpty()) name = prefix + "/" + name;
        long size = octal(header, 124, 12); int mode = (int) octal(header, 100, 8);
        char type = (char) header[156]; String link = str(header, 157, 100);
        if (type == 'L') { longName = new String(readN(in, size), StandardCharsets.UTF_8).trim(); skipPad(in, size); continue; }
        if (longName != null) { name = longName; longName = null; }
        if (type == 'x' || type == 'g') { skipN(in, size); skipPad(in, size); continue; } // pax
        String clean = name.replaceAll("^\\./", "").replaceAll("/+$", "");
        if (clean.isEmpty() || clean.contains("..")) { skipN(in, size); skipPad(in, size); continue; }
        File out = new File(dest, clean);
        if (type == '5') { out.mkdirs(); }
        else if (type == '2') { out.getParentFile().mkdirs(); if (out.exists()) deleteTree(out);
          try { Os.symlink(link, out.getAbsolutePath()); } catch (Exception e) { print("symlink skip " + clean + ": " + e + "\n"); } }
        else if (type == '1') { out.getParentFile().mkdirs(); if (out.exists()) deleteTree(out);
          String target = link.replaceAll("^\\./", "");
          try { Os.symlink("/" + target, out.getAbsolutePath()); } catch (Exception e) { print("hardlink skip " + clean + "\n"); } }
        else if (type == '0' || type == 0) { out.getParentFile().mkdirs();
          try (OutputStream os = new BufferedOutputStream(new FileOutputStream(out))) {
            long left = size; byte[] buf = new byte[65536];
            while (left > 0) { int n = in.read(buf, 0, (int) Math.min(buf.length, left));
              if (n < 0) throw new EOFException(clean); os.write(buf, 0, n); left -= n; } }
          out.setReadable(true, false); out.setWritable((mode & 0200) != 0, true);
          out.setExecutable((mode & 0100) != 0, false); files++;
          skipPad(in, size); continue;
        } // device/fifo nodes skipped (proot binds host /dev)
        skipN(in, size); skipPad(in, size);
      }
    }
    print("Extracted " + files + " files.\n");
    if (!new File(dest, "bin/busybox").exists()) throw new IOException("bin/busybox missing after extract");
  }
  private boolean readFully(InputStream in, byte[] b) throws IOException {
    int off = 0; while (off < b.length) { int n = in.read(b, off, b.length - off);
      if (n < 0) return off > 0; off += n; } return true; }
  private byte[] readN(InputStream in, long n) throws IOException {
    byte[] b = new byte[(int) n]; int off = 0;
    while (off < n) { int r = in.read(b, off, (int) n - off); if (r < 0) throw new EOFException(); off += r; } return b; }
  private void skipN(InputStream in, long n) throws IOException { readN(in, n); }
  private void skipPad(InputStream in, long size) throws IOException {
    long pad = (512 - (size % 512)) % 512; if (pad > 0) readN(in, pad); }
  private boolean isZero(byte[] b) { for (byte x : b) if (x != 0) return false; return true; }
  private String str(byte[] b, int off, int len) {
    int end = off; while (end < off + len && b[end] != 0) end++;
    return new String(b, off, end - off, StandardCharsets.UTF_8).trim(); }
  private long octal(byte[] b, int off, int len) {
    String s = str(b, off, len).trim(); if (s.isEmpty()) return 0;
    try { return Long.parseLong(s, 8); } catch (NumberFormatException e) { return 0; } }
  private void configureRootfs(File r) throws IOException {
    write(new File(r, "etc/resolv.conf"), "nameserver 1.1.1.1\nnameserver 8.8.8.8\n");
    write(new File(r, "etc/apk/repositories"),
      "https://dl-cdn.alpinelinux.org/alpine/v3.22/main\nhttps://dl-cdn.alpinelinux.org/alpine/v3.22/community\n");
    write(new File(r, "etc/hostname"), "pocketvm\n");
    write(new File(r, "etc/hosts"), "127.0.0.1 localhost pocketvm\n::1 localhost\n");
    new File(r, "root").mkdirs(); new File(r, "tmp").mkdirs(); new File(r, "mnt/shared").mkdirs();
    write(new File(r, "root/.profile"),
      "export PS1='pocketvm:\\w# '\nexport HOME=/root\necho \"Alpine guest ready. Try: cat /etc/os-release ; uname -a ; ls / ; apk update\"\n");
  }
  private void write(File f, String s) throws IOException {
    f.getParentFile().mkdirs();
    try (FileWriter w = new FileWriter(f)) { w.write(s); } }
  // ---- boot real guest under proot ----
  private void boot() {
    if (guest != null && guest.isAlive()) { print("Guest already running.\n"); return; }
    if (!installed()) { print("Install Alpine first.\n"); return; }
    bootBtn.setEnabled(false);
    new Thread(() -> {
      try {
        File nl = new File(getApplicationInfo().nativeLibraryDir);
        File libDir = new File(filesDir, "lib"); libDir.mkdirs();
        copy(new File(nl, "libtalloc.so"), new File(libDir, "libtalloc.so.2"));
        copy(new File(nl, "libandroidshmem.so"), new File(libDir, "libandroid-shmem.so"));
        File tmp = new File(filesDir, "tmp"); tmp.mkdirs();
        File shared = new File(filesDir, "shared"); shared.mkdirs();
        File fake = new File(filesDir, "fakeproc"); fake.mkdirs();
        write(new File(fake, "stat"), "cpu  0 0 0 0 0 0 0 0 0 0\n");
        write(new File(fake, "loadavg"), "0.00 0.00 0.00 1/1 1\n");
        write(new File(fake, "uptime"), "0.00 0.00\n");
        write(new File(fake, "version"), "Linux version 6.18.0-pocketvm (host kernel via proot)\n");
        write(new File(fake, "vmstat"), "nr_free_pages 0\n");
        File devshm = new File(filesDir, "devshm"); devshm.mkdirs();
        ProcessBuilder pb = new ProcessBuilder(
          new File(nl, "libproot.so").getAbsolutePath(),
          "--kill-on-exit", "--link2symlink", "-0", "-r", rootfs.getAbsolutePath(),
          "-b", "/dev", "-b", "/proc", "-b", "/sys",
          "-b", devshm.getAbsolutePath() + ":/dev/shm",
          "-b", "/dev/urandom:/dev/random",
          "-b", "/proc/self/fd/0:/dev/stdin", "-b", "/proc/self/fd/1:/dev/stdout",
          "-b", "/proc/self/fd/2:/dev/stderr", "-b", "/proc/self/fd:/dev/fd",
          "-b", new File(fake,"stat").getAbsolutePath() + ":/proc/stat",
          "-b", new File(fake,"loadavg").getAbsolutePath() + ":/proc/loadavg",
          "-b", new File(fake,"uptime").getAbsolutePath() + ":/proc/uptime",
          "-b", new File(fake,"version").getAbsolutePath() + ":/proc/version",
          "-b", new File(fake,"vmstat").getAbsolutePath() + ":/proc/vmstat",
          "-b", shared.getAbsolutePath() + ":/mnt/shared",
          "-w", "/root", "/usr/bin/env", "-i",
          "HOME=/root", "TERM=xterm-256color", "LANG=C.UTF-8", "TMPDIR=/tmp", "SHELL=/bin/sh",
          "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
          "/bin/sh", "-l");
        pb.redirectErrorStream(true);
        pb.environment().clear(); // guest env set via env -i above; no bionic LD_* leak into musl
        pb.environment().put("PROOT_LOADER", new File(nl, "libprootloader.so").getAbsolutePath());
        pb.environment().put("PROOT_LOADER_32", new File(nl, "libprootloader32.so").getAbsolutePath());
        pb.environment().put("PROOT_TMP_DIR", tmp.getAbsolutePath());
        pb.environment().put("LD_LIBRARY_PATH", libDir.getAbsolutePath() + ":" + nl.getAbsolutePath());
        pb.environment().put("TMPDIR", tmp.getAbsolutePath());
        print("Booting Alpine guest: proot -0 -r " + rootfs + " /bin/sh -l\n"
            + "Shared folder: " + shared + " -> guest /mnt/shared\n"
            + "Network: host network via proot (no separate NAT); apk should work if DNS resolves.\n");
        guest = pb.start();
        guestIn = new BufferedWriter(new OutputStreamWriter(guest.getOutputStream(), StandardCharsets.UTF_8));
        new Thread(() -> { try (BufferedReader r = new BufferedReader(
            new InputStreamReader(guest.getInputStream(), StandardCharsets.UTF_8))) {
            char[] buf = new char[4096]; int n;
            while ((n = r.read(buf)) > 0) print(new String(buf, 0, n));
          } catch (IOException ignored) {} }).start();
        int code = guest.waitFor();
        print("\n[guest exited code=" + code + "]\n");
      } catch (Throwable e) { print("BOOT FAILED: " + e + "\n"); }
      guest = null; guestIn = null;
      runOnUiThread(() -> bootBtn.setEnabled(true));
    }).start();
  }
  private void copy(File src, File dst) throws IOException {
    if (!src.exists()) throw new IOException("missing " + src);
    try (InputStream in = new FileInputStream(src); OutputStream out = new FileOutputStream(dst)) {
      byte[] buf = new byte[65536]; int n; while ((n = in.read(buf)) > 0) out.write(buf, 0, n); }
    dst.setExecutable(true, false);
  }
  private void send(String cmd) {
    if (cmd == null || cmd.trim().isEmpty()) return;
    if (guest == null || !guest.isAlive() || guestIn == null) { print("Guest not running. Tap Boot shell first.\n"); return; }
    print("$ " + cmd + "\n");
    new Thread(() -> { try { guestIn.write(cmd); guestIn.write("\n"); guestIn.flush(); }
      catch (IOException e) { print("stdin failed: " + e + "\n"); } }).start();
  }
  private void ctrlC() {
    if (guest == null || !guest.isAlive()) { print("Guest not running.\n"); return; }
    try { java.lang.reflect.Field f = guest.getClass().getDeclaredField("pid"); f.setAccessible(true);
      Os.kill(f.getInt(guest), 2); print("[SIGINT sent]\n");
    } catch (Throwable e) { print("Ctrl-C failed (" + e + "), use Stop.\n"); }
  }
  private void stopGuest() {
    if (guest != null && guest.isAlive()) { guest.destroy(); print("[guest stop requested]\n"); }
    else print("Guest not running.\n");
  }
  private void resetRootfs() {
    if (guest != null && guest.isAlive()) { print("Stop guest before reset.\n"); return; }
    new Thread(() -> { deleteTree(rootfs); new File(filesDir, ALPINE_FILE).delete();
      print("Rootfs deleted. Tap Download + install Alpine to reinstall.\n"); }).start();
  }
  private void deleteTree(File f) {
    if (f == null || !f.exists()) return;
    if (f.isDirectory() && !isSymlink(f)) { File[] kids = f.listFiles();
      if (kids != null) for (File k : kids) deleteTree(k); }
    f.delete();
  }
  private boolean isSymlink(File f) {
    try { return !f.getCanonicalPath().equals(f.getAbsolutePath()); } catch (IOException e) { return false; } }
  private long treeSize(File f) {
    if (f.isFile()) return f.length(); long s = 0; File[] kids = f.listFiles();
    if (kids != null) for (File k : kids) if (!isSymlink(k)) s += treeSize(k); return s;
  }
}
