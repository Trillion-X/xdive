/// The app's own few lines in the room page. They copy nothing of the page: they press its buttons, hand a finished stroke to
/// its own sender (which locks it for the room), and say what the page shows, so the phone can draw the rest itself.
///
/// The page is kept by others and may change. When a piece this leans on is missing, `own` says so: the page then keeps its own
/// buttons, and the phone puts none of its own over it.
///
/// Nothing here reads, keeps or tells the room's token or its key.
enum RoomPageScript {
    /// What the page says to the phone goes through this name.
    static let handler = "xdiveRoom"

    static let source = #"""
    (() => {
      if (window.__xdiveRoom) return;
      const tell = (kind, more) => { try { window.webkit.messageHandlers.xdiveRoom.postMessage({ kind, ...more }); } catch {} };
      const at = (id) => document.getElementById(id);
      const shown = (el) => !!el && getComputedStyle(el).display !== 'none';

      // Every connection the page opens, to ask how loud the voice in it is.
      const lines = new Set();
      const Line = window.RTCPeerConnection;
      if (Line) window.RTCPeerConnection = new Proxy(Line, { construct(made, args, as) { const line = Reflect.construct(made, args, as); lines.add(line); return line; } });

      // The page's own microphone, for the wave on the phone's key.
      let hears = null, loud = null;
      const devices = navigator.mediaDevices;
      if (devices && devices.getUserMedia) {
        const open = devices.getUserMedia.bind(devices);
        devices.getUserMedia = async (wish) => {
          const stream = await open(wish);
          try {
            if (stream.getAudioTracks().length) {
              const audio = new (window.AudioContext || window.webkitAudioContext)();
              hears = audio.createAnalyser(); hears.fftSize = 512; loud = new Float32Array(512);
              audio.createMediaStreamSource(stream).connect(hears);
            }
          } catch {}
          return stream;
        };
      }
      const volume = () => {
        if (!hears || !voiceOn()) return 0;
        hears.getFloatTimeDomainData(loud);
        let sum = 0; for (const x of loud) sum += x * x;
        return Math.sqrt(sum / loud.length);
      };

      // The page gives its drawing layer one listener: the one that locks what was drawn and sends it to the others.
      let layer = null, send = null;
      Object.defineProperty(window, 'xdiveLayerBridge', { configurable: true, get: () => layer, set: (now) => {
        layer = now;
        if (!now || typeof now.onEvent !== 'function') return;
        const listen = now.onEvent.bind(now);
        now.onEvent = (sender) => { send = send || sender; return listen(sender); };
      } });

      // The page's own buttons and words step aside for the phone's, and its ground for the light behind it.
      const style = document.createElement('style');
      style.textContent = `
        html, body, .stage-wrap, #remoteVideo, #fallbackImg, #screen-layer-root, #screen-layer-root .sl-root { background: transparent !important; }
        #remoteVideo, #fallbackImg { object-fit: fill !important; }
        html.xdive-phone :is(.room-bar, #mobileDock, #handoffLayer, #toast, #emptyState, #btnPlayVideo, .sl-toolbar-shell, .sl-layers-hud) { visibility: hidden !important; pointer-events: none !important; }`;
      document.documentElement.append(style);
      document.documentElement.classList.add('xdive-phone');

      const voiceOn = () => !!at('btnDockVoice')?.classList.contains('is-active');
      // What the phone last wanted of the microphone. It may open late, when they want quiet again: then it's shut in the same moment.
      let wanted = null;
      const heed = () => { if (wanted === false && voiceOn()) at('btnDockVoice').click(); look(); };
      const pieces = () => at('btnDockVoice') && at('remoteVideo') && at('stage') && layer && send;

      // Where the shared picture is in the page, in its own points.
      const picture = () => {
        const video = at('remoteVideo'), still = at('fallbackImg');
        const live = !!video?.srcObject && video.videoWidth > 0;
        const [w, h] = live ? [video.videoWidth, video.videoHeight] : shown(still) && still.naturalWidth > 0 ? [still.naturalWidth, still.naturalHeight] : [0, 0];
        return { w, h, el: live ? video : w ? still : null };
      };
      const place = (u, v) => {
        const box = at('stage').getBoundingClientRect(), { w, h } = picture();
        const by = Math.min(box.width / (w || box.width), box.height / (h || box.height));
        return [box.left + (box.width - (w || box.width) * by) / 2 + u * (w || box.width) * by, box.top + (box.height - (h || box.height) * by) / 2 + v * (h || box.height) * by];
      };

      let last = '';
      const look = () => {
        const { w, h } = picture();
        const now = {
          line: at('statusBadge')?.textContent || '', words: at('emptyTitle')?.textContent || '', w, h, voice: voiceOn(),
          me: document.body?.dataset?.actorId || '',
          screens: [...document.querySelectorAll('.surface-btn')].map((b) => ({ name: b.textContent, on: b.classList.contains('active') })),
        };
        const text = JSON.stringify(now);
        if (text !== last) { last = text; tell('state', now); }
      };

      let wasLoud = false, isQuiet = false;
      const listen = () => {
        const others = {};
        if (isQuiet) for (const voice of document.querySelectorAll('audio')) voice.muted = true;
        for (const line of lines) {
          if (line.connectionState === 'closed') { lines.delete(line); continue; }
          const name = /a=ice-ufrag:(\S+)/.exec(line.remoteDescription?.sdp || '')?.[1];
          const ear = name && line.getReceivers().find((r) => r.track?.kind === 'audio' && r.track.readyState === 'live');
          const level = ear?.getSynchronizationSources?.()[0]?.audioLevel;
          if (level > 0.002) others[name] = level;
        }
        const me = volume(), isLoud = me > 0.002 || Object.keys(others).length > 0;
        if (isLoud || wasLoud) tell('voices', { me, others });
        wasLoud = isLoud;
      };

      // A few colours of the picture, so the light around it is the picture's own.
      const small = document.createElement('canvas'); small.width = 3; small.height = 3;
      let glow = '';
      const shine = () => {
        const { el } = picture();
        if (!el) { if (glow) { glow = ''; tell('light', { colours: [] }); } return; }
        try {
          const brush = small.getContext('2d', { willReadFrequently: true });
          brush.drawImage(el, 0, 0, 3, 3);
          const data = brush.getImageData(0, 0, 3, 3).data, colours = [];
          for (let i = 0; i < 36; i += 4) colours.push('#' + [0, 1, 2].map((c) => (data[i + c] & 0xf8).toString(16).padStart(2, '0')).join(''));
          if (colours.join() !== glow) { glow = colours.join(); tell('light', { colours }); }
        } catch {}
      };

      let toast = null;
      const watch = () => {
        toast = at('toast');
        if (toast) new MutationObserver(() => { if (toast.classList.contains('show')) tell('said', { words: toast.textContent || '' }); })
          .observe(toast, { attributes: true, attributeFilter: ['class'], childList: true });
        // The clock of a page nobody sees runs slowly, so the phone hears of the microphone the moment it changes.
        if (at('btnDockVoice')) new MutationObserver(heed).observe(at('btnDockVoice'), { attributes: true, attributeFilter: ['class'] });
        setInterval(look, 200); setInterval(listen, 80); setInterval(shine, 900);
        let tries = 0;
        const own = setInterval(() => {
          tries += 1;
          if (pieces()) { clearInterval(own); tell('ready', {}); }
          else if (tries > 60) { clearInterval(own); wanted = null; document.documentElement.classList.remove('xdive-phone'); tell('own', {}); }
        }, 250);
      };
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', watch); else watch();

      const put = (operation) => {
        if (!layer || !send) return false;
        layer.pushOperation(operation);
        send({ type: 'mark:operation', payload: { operation } });
        return true;
      };
      const base = (id) => {
        const state = layer.getState();
        return { id, target: state.target, made_by: state.actor, layer_path: state.activeLayerPath, created_at: new Date().toISOString() };
      };

      window.__xdiveRoom = {
        // On or off as the phone wants it, however often it says so. Where the page shows keys of its own, the last word is theirs.
        voice(on) { wanted = document.documentElement.classList.contains('xdive-phone') ? on : null; if (voiceOn() !== on) at('btnDockVoice')?.click(); },
        quiet(on) { isQuiet = on; for (const voice of document.querySelectorAll('audio')) voice.muted = on; },
        show(index) { document.querySelectorAll('.surface-btn')[index]?.click(); },
        // This person's own pointer, on everybody's screen.
        point(u, v) {
          const [x, y] = place(u, v);
          window.dispatchEvent(new PointerEvent('pointermove', { clientX: x, clientY: y, pointerType: 'touch' }));
        },
        lift() { document.documentElement.dispatchEvent(new PointerEvent('pointerleave')); },
        draw(id, points, colour, width, fades) {
          if (!layer || !send) return false;
          const camera = layer.getCamera?.() || {}, zoom = camera.zoom || 1;
          const values = points.map(([u, v]) => { const [x, y] = place(u, v); return { values: [(x - (camera.pan_x || 0)) / zoom, (y - (camera.pan_y || 0)) / zoom] }; });
          const drawn = put({ ...base(id), tool_ref: 'tool:draw', style_ref: 'style:ink-accent', ...(fades ? { fade_policy: fades } : {}),
            body: { coordinate_sets: [{ id: 'path:0', refs: [id], closed: false, points: values }], style: { stroke: colour, stroke_width: width, glow: false }, effects: {} } });
          // Its layer looks for marks that fade only when it is told something about fading.
          if (fades) layer.setState({ defaultMarkFade: null });
          return drawn;
        },
        erase(id, marks) {
          return layer ? put({ ...base(id), tool_ref: 'tool:erase', body: { coordinate_sets: [], effects: { hide_refs: marks } } }) : false;
        },
      };
    })();
    """#
}
