// <barcode> on Android: Camera2 into a TextureView, cropped to fill the box the layout gives
// it, and small YUV frames read by ML Kit's barcode scanner (bundled with the app). Codes and
// failures go to the NativeView's handler (src/barcode.esk).
package org.eskiu.barcode;

import android.Manifest;
import android.annotation.SuppressLint;
import android.content.Context;
import android.graphics.ImageFormat;
import android.graphics.Matrix;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.Image;
import android.media.ImageReader;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Size;
import android.view.Surface;
import android.view.TextureView;
import android.view.View;
import com.google.mlkit.vision.barcode.BarcodeScanner;
import com.google.mlkit.vision.barcode.BarcodeScannerOptions;
import com.google.mlkit.vision.barcode.BarcodeScanning;
import com.google.mlkit.vision.barcode.common.Barcode;
import com.google.mlkit.vision.common.InputImage;
import java.util.Arrays;
import java.util.HashMap;
import org.eskiu.ui.UiActivity;

public final class BarcodeView extends TextureView implements TextureView.SurfaceTextureListener {
    private static final HashMap<String, Integer> FORMATS = new HashMap<>();
    static {
        FORMATS.put("qr", Barcode.FORMAT_QR_CODE); FORMATS.put("aztec", Barcode.FORMAT_AZTEC);
        FORMATS.put("datamatrix", Barcode.FORMAT_DATA_MATRIX); FORMATS.put("pdf417", Barcode.FORMAT_PDF417);
        FORMATS.put("ean13", Barcode.FORMAT_EAN_13); FORMATS.put("ean8", Barcode.FORMAT_EAN_8);
        FORMATS.put("upca", Barcode.FORMAT_UPC_A); FORMATS.put("upce", Barcode.FORMAT_UPC_E);
        FORMATS.put("code128", Barcode.FORMAT_CODE_128); FORMATS.put("code39", Barcode.FORMAT_CODE_39);
        FORMATS.put("code93", Barcode.FORMAT_CODE_93); FORMATS.put("itf", Barcode.FORMAT_ITF);
        FORMATS.put("codabar", Barcode.FORMAT_CODABAR);
    }

    private final UiActivity.ViewEvents events;
    // The camera opens and closes on the main thread; openCamera answers later. `opening` is
    // the turn it will answer (-1 for none); `turn` counts the closes, so an answer to an open that was closed since is known;
    // `wanted` whether the camera should be on, to open again after such an answer.
    private int opening = -1;
    private boolean wanted;
    private volatile int turn;
    private CameraDevice device;
    private CameraCaptureSession session;
    private ImageReader frames;
    private Size preview;
    private int sensorOrientation;
    // The screen's rotation in degrees when the preview was placed (crop).
    private volatile int display;
    private HandlerThread thread;
    private Handler handler;
    private BarcodeScanner scanner;
    private String formats = "all";
    private volatile boolean scanning = true;
    // Whether the scanner reads an image; it and `frames` are set under `lock`, since closing
    // a reader frees the image being read.
    private boolean busy;
    private final Object lock = new Object();
    // When each code was last seen.
    private final java.util.HashMap<String, Long> seen = new java.util.HashMap<>();

    // barcode_supported (barcode.c): the device has a camera. ML Kit's scanner is bundled.
    public static boolean supported() {
        UiActivity activity = UiActivity.current();
        return activity != null && activity.getPackageManager().hasSystemFeature(android.content.pm.PackageManager.FEATURE_CAMERA_ANY);
    }

    public static void setup() {
        UiActivity.registerView("barcode", new UiActivity.ViewFactory() {
            @Override public View create(Context context, UiActivity.ViewEvents events) { return new BarcodeView(context, events); }
            @Override public void set(View view, String name, String value) {
                BarcodeView scanner = (BarcodeView)view;
                if (name.equals("scanning")) scanner.scanning = !value.equals("0");
                else if (name.equals("formats")) {
                    String next = value.isEmpty() ? "all" : value;
                    if (!next.equals(scanner.formats)) { scanner.formats = next; if (scanner.isAttachedToWindow()) scanner.makeScanner(); }
                }
            }
        });
    }

    BarcodeView(Context context, UiActivity.ViewEvents events) {
        super(context);
        this.events = events;
        setSurfaceTextureListener(this);
        makeScanner();
    }

    private void makeScanner() {
        if (scanner != null) scanner.close();
        scanner = null;
        int first = 0;
        int[] more = new int[0];
        if (!formats.equals("all")) {
            java.util.ArrayList<Integer> list = new java.util.ArrayList<>();
            for (String name : formats.split(",")) { Integer f = FORMATS.get(name.trim()); if (f != null) list.add(f); }
            // No format it knows: nothing to read, as on the other platforms.
            if (list.isEmpty()) return;
            first = list.get(0);
            more = new int[list.size() - 1];
            for (int i = 1; i < list.size(); i++) more[i - 1] = list.get(i);
        }
        BarcodeScannerOptions options = first == 0 ? new BarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_ALL_FORMATS).build()
            : new BarcodeScannerOptions.Builder().setBarcodeFormats(first, more).build();
        scanner = BarcodeScanning.getClient(options);
    }

    private void emit(String name, String payload) { post(() -> events.emit(name, payload)); }

    // Moved to another place in the tree (detached, then attached): a scanner again.
    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        if (scanner == null) makeScanner();
    }

    @Override protected void onDetachedFromWindow() {
        close();
        if (scanner != null) { scanner.close(); scanner = null; }
        super.onDetachedFromWindow();
    }

    @Override protected void onWindowVisibilityChanged(int visibility) {
        super.onWindowVisibilityChanged(visibility);
        if (visibility != VISIBLE) close();
        else if (isAvailable() && device == null && isAttachedToWindow()) open();
    }

    @Override public void onSurfaceTextureAvailable(SurfaceTexture texture, int width, int height) {
        UiActivity.requestPermissions(new String[] {Manifest.permission.CAMERA}, granted -> {
            if (!granted) { emit("denied", ""); return; }
            if (isAttachedToWindow()) open();
        });
    }
    @Override public void onSurfaceTextureSizeChanged(SurfaceTexture texture, int width, int height) { crop(); }
    @Override public boolean onSurfaceTextureDestroyed(SurfaceTexture texture) { close(); return true; }
    // Turned from one side to the other the view keeps its size, so nothing else tells.
    @Override public void onSurfaceTextureUpdated(SurfaceTexture texture) {
        if (getDisplay() != null && getDisplay().getRotation() * 90 != display) crop();
    }

    @SuppressLint("MissingPermission")
    private void open() {
        if (thread != null) return;
        wanted = true;
        if (opening >= 0) return;
        if (getContext().checkSelfPermission(Manifest.permission.CAMERA) != android.content.pm.PackageManager.PERMISSION_GRANTED) return;
        CameraManager manager = (CameraManager)getContext().getSystemService(Context.CAMERA_SERVICE);
        try {
            String chosen = null;
            for (String id : manager.getCameraIdList()) {
                Integer lens = manager.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING);
                if (lens != null && lens == CameraCharacteristics.LENS_FACING_BACK) { chosen = id; break; }
                if (chosen == null) chosen = id;
            }
            if (chosen == null) { emit("unavailable", ""); return; }
            CameraCharacteristics info = manager.getCameraCharacteristics(chosen);
            Integer orientation = info.get(CameraCharacteristics.SENSOR_ORIENTATION);
            sensorOrientation = orientation == null ? 90 : orientation;
            StreamConfigurationMap map = info.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            preview = largest(map.getOutputSizes(SurfaceTexture.class), 1920);
            // Small frames are enough for codes and keep each scan quick.
            Size scan = largest(map.getOutputSizes(ImageFormat.YUV_420_888), 1280);
            thread = new HandlerThread("barcode");
            thread.start();
            handler = new Handler(thread.getLooper());
            frames = ImageReader.newInstance(scan.getWidth(), scan.getHeight(), ImageFormat.YUV_420_888, 2);
            frames.setOnImageAvailableListener(this::frameReady, handler);
            int mine = turn;
            opening = mine;
            manager.openCamera(chosen, new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice opened) {
                    if (gone(opened, mine)) return;
                    device = opened;
                    handler.post(() -> startPreview(opened, mine));
                }
                @Override public void onDisconnected(CameraDevice lost) { if (!gone(lost, mine)) { lost.close(); close(); } }
                @Override public void onError(CameraDevice failed, int error) {
                    if (gone(failed, mine)) return;
                    failed.close();
                    close();
                    emit("unavailable", "");
                }
            }, new Handler(android.os.Looper.getMainLooper()));
        } catch (CameraAccessException | RuntimeException error) {
            opening = -1;
            close();
            emit("unavailable", "");
        }
    }

    // The camera answered: whether the open it answers was closed meanwhile. That camera is
    // closed, and opened again when it is wanted (with what changed since).
    private boolean gone(CameraDevice camera, int mine) {
        if (opening == mine) opening = -1;
        if (mine == turn) return false;
        camera.close();
        if (wanted && thread == null) open();
        return true;
    }

    // The largest size whose longer side is at most `limit`.
    private static Size largest(Size[] sizes, int limit) {
        Size best = sizes[0];
        long area = 0;
        for (Size size : sizes) {
            long a = (long)size.getWidth() * size.getHeight();
            if (Math.max(size.getWidth(), size.getHeight()) <= limit && a > area) { best = size; area = a; }
        }
        return best;
    }

    // On the camera's thread, as the system takes a while to configure the streams.
    private void startPreview(CameraDevice opened, int mine) {
        try {
            SurfaceTexture texture = getSurfaceTexture();
            ImageReader reader = frames;
            if (texture == null || reader == null || mine != turn) return;
            texture.setDefaultBufferSize(preview.getWidth(), preview.getHeight());
            Surface surface = new Surface(texture);
            CaptureRequest.Builder request = opened.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            request.addTarget(surface);
            request.addTarget(reader.getSurface());
            java.util.List<Surface> targets = Arrays.asList(surface, reader.getSurface());
            opened.createCaptureSession(targets, new CameraCaptureSession.StateCallback() {
                @Override public void onConfigured(CameraCaptureSession configured) {
                    if (mine != turn) return;
                    try {
                        request.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE);
                        configured.setRepeatingRequest(request.build(), null, handler);
                    } catch (CameraAccessException | RuntimeException error) { return; /* closed meanwhile */ }
                    session = configured;
                    crop();
                }
                @Override public void onConfigureFailed(CameraCaptureSession failed) { if (mine == turn) emit("unavailable", ""); }
            }, new Handler(android.os.Looper.getMainLooper()));
        } catch (CameraAccessException | RuntimeException error) {
            if (mine == turn) emit("unavailable", "");
        }
    }

    // As the camera package's view: the sensor's landscape buffer turned upright and scaled to
    // cover the view.
    private void crop() {
        if (preview == null || getWidth() == 0 || getHeight() == 0) return;
        boolean turned = sensorOrientation % 180 != 0;
        float bufferWidth = turned ? preview.getHeight() : preview.getWidth();
        float bufferHeight = turned ? preview.getWidth() : preview.getHeight();
        display = getDisplay() == null ? 0 : getDisplay().getRotation() * 90;
        boolean side = display % 180 != 0;
        float cover = Math.max(getWidth() / (side ? bufferHeight : bufferWidth), getHeight() / (side ? bufferWidth : bufferHeight));
        Matrix matrix = new Matrix();
        matrix.setScale(bufferWidth * cover / getWidth(), bufferHeight * cover / getHeight(), getWidth() / 2f, getHeight() / 2f);
        matrix.postRotate(-display, getWidth() / 2f, getHeight() / 2f);
        setTransform(matrix);
    }

    // One frame at a time goes to the scanner; frames that come while it works are dropped.
    private void frameReady(ImageReader reader) {
        Image image;
        BarcodeScanner current = scanner;
        synchronized (lock) {
            if (frames != reader) return;
            image = reader.acquireLatestImage();
            if (image == null) return;
            if (!scanning || busy || current == null) { image.close(); return; }
            busy = true;
        }
        current.process(InputImage.fromMediaImage(image, (sensorOrientation - display + 360) % 360))
            .addOnSuccessListener(codes -> {
                if (seen.size() > 200) {
                    long old = SystemClock.elapsedRealtime() - 1500;
                    seen.values().removeIf(when -> when < old);
                }
                for (Barcode code : codes) {
                    String value = code.getRawValue();
                    if (value == null || !scanning) continue;
                    long now = SystemClock.elapsedRealtime();
                    String found = formatName(code.getFormat()) + " " + value;
                    Long last = seen.put(found, now);
                    if (last == null || now - last >= 1500) emit("code", found);
                }
            })
            .addOnCompleteListener(task -> {
                image.close();
                synchronized (lock) {
                    busy = false;
                    if (frames != reader) reader.close();
                }
            });
    }

    private static String formatName(int format) {
        for (java.util.Map.Entry<String, Integer> entry : FORMATS.entrySet()) if (entry.getValue() == format) return entry.getKey();
        return "unknown";
    }

    private void close() {
        wanted = false;
        turn++;
        if (session != null) { session.close(); session = null; }
        if (device != null) { device.close(); device = null; }
        synchronized (lock) {
            // While an image is being read, its reader closes when that ends.
            if (frames != null && !busy) frames.close();
            frames = null;
        }
        if (thread != null) { thread.quitSafely(); thread = null; }
    }
}
