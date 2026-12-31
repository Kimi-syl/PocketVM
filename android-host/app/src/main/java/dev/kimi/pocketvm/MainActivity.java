package dev.kimi.pocketvm;
import android.app.Activity; import android.os.Bundle; import android.widget.TextView;
public class MainActivity extends Activity {
  protected void onCreate(Bundle b) { super.onCreate(b);
    TextView t = new TextView(this);
    t.setText("PocketVM Android prototype\nnativeLibraryDir=" +
      getApplicationInfo().nativeLibraryDir + "\nfilesDir=" + getFilesDir() +
      "\nGuest boot not wired yet: needs libvmlinux.so + libstub.so + rootfs.");
    setContentView(t); }
}
