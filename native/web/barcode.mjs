// <barcode> on the web: the "barcode" view, a <video> on getUserMedia (cropped to fill its box)
// read by the browser's BarcodeDetector five times a second. Browsers without BarcodeDetector
// (Firefox, desktop Safari) say unavailable.
const names = {qr: 'qr_code', aztec: 'aztec', datamatrix: 'data_matrix', pdf417: 'pdf417', ean13: 'ean_13',
  ean8: 'ean_8', upca: 'upc_a', upce: 'upc_e', code128: 'code_128', code39: 'code_39', code93: 'code_93',
  itf: 'itf', codabar: 'codabar'};
const formatOf = detected => Object.keys(names).find(key => names[key] === detected) || 'unknown';

export function setup(ui) {
  ui.registerView('barcode', {
    create(emit) {
      const video = document.createElement('video');
      video.autoplay = true;
      video.muted = true;
      video.playsInline = true;
      Object.assign(video.style, {width: '100%', height: '100%', objectFit: 'cover', background: '#000'});
      let stream = null, timer = 0, detector = null, scanning = true, formats = 'all', disposed = false, stopWaiting = null;
      const seen = new Map();   // when each code was last seen
      const makeDetector = () => {
        const wanted = formats === 'all' ? Object.values(names) : formats.split(',').map(f => names[f.trim()]).filter(Boolean);
        try { detector = new window.BarcodeDetector({formats: wanted}); } catch (e) { detector = null; }
      };
      const scan = async () => {
        if (!scanning || !detector || video.readyState < 2) return;
        let codes = [];
        try { codes = await detector.detect(video); } catch (e) { return; }
        if (seen.size > 200) for (const [key, when] of seen) if (performance.now() - when >= 1500) seen.delete(key);
        for (const code of codes) {
          const now = performance.now();
          const found = `${formatOf(code.format)} ${code.rawValue}`, last = seen.get(found);
          seen.set(found, now);
          if (last === undefined || now - last >= 1500) emit('code', found);
        }
      };
      if (!('BarcodeDetector' in window) || !navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
        setTimeout(() => emit('unavailable', ''), 0);
      } else {
        makeDetector();
        // A browser can have BarcodeDetector with no detector behind it (no formats), or refuse
        // the formats asked for: say unavailable then, rather than show a camera that reads
        // nothing.
        const known = typeof window.BarcodeDetector.getSupportedFormats === 'function'
          ? window.BarcodeDetector.getSupportedFormats() : Promise.resolve(Object.values(names));
        known.catch(() => []).then(list => {
          if (disposed) return;
          if (!detector || !list || list.length === 0) { emit('unavailable', ''); return; }
          let asking = false;
          const open = () => {
            if (disposed || stream || asking) return;
            asking = true;
            navigator.mediaDevices.getUserMedia({video: {facingMode: 'environment'}}).then(s => {
              asking = false;
              if (disposed) { s.getTracks().forEach(track => track.stop()); return; }
              stream = s; video.srcObject = s; timer = setInterval(scan, 200);
            }, error => { asking = false; emit(error && error.name === 'NotAllowedError' ? 'denied' : 'unavailable', ''); });
          };
          open();
          // Allowed later in the browser's settings, or a camera plugged in: try again.
          navigator.mediaDevices.addEventListener('devicechange', open);
          stopWaiting = () => navigator.mediaDevices.removeEventListener('devicechange', open);
          if (navigator.permissions) navigator.permissions.query({name: 'camera'}).then(status => {
            status.onchange = () => { if (status.state === 'granted') open(); };
          }, () => {});
        });
      }
      return {
        element: video,
        set(name, value) {
          if (name === 'scanning') scanning = value !== '0';
          else if (name === 'formats') {
            formats = value || 'all';
            if (detector) { makeDetector(); if (!detector) emit('unavailable', ''); }
          }
        },
        dispose() {
          disposed = true;
          if (stopWaiting) stopWaiting();
          clearInterval(timer);
          if (stream) stream.getTracks().forEach(track => track.stop());
        },
      };
    },
  });
}
