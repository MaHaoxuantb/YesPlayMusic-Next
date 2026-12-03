(() => {
  const CLIENT_ID_KEY = 'ypm_remote_client_id';
  const DEVICE_NAME_KEY = 'ypm_remote_device_name';

  let clientId = localStorage.getItem(CLIENT_ID_KEY);
  if (!clientId) {
    clientId = 'phone-' + Math.random().toString(36).slice(2, 10) + Date.now().toString(36);
    localStorage.setItem(CLIENT_ID_KEY, clientId);
  }

  function defaultDeviceName() {
    const saved = localStorage.getItem(DEVICE_NAME_KEY);
    if (saved) return saved;
    const ua = navigator.userAgent || '';
    if (/iPhone/i.test(ua)) return 'iPhone Speaker';
    if (/iPad/i.test(ua)) return 'iPad Speaker';
    if (/Android/i.test(ua)) return 'Android Speaker';
    if (/Macintosh/i.test(ua)) return 'Mac Browser';
    return 'Phone Browser';
  }

  function detectKind() {
    return /Mobi|Android|iPhone|iPad|iPod/i.test(navigator.userAgent || '') ? 'phone' : 'browser';
  }

  const $ = (id) => document.getElementById(id);
  const audio = new Audio();
  audio.preload = 'auto';

  let state = null;
  let ws = null;
  let activeRemote = false;
  let generation = -1;
  let loadedKey = '';
  let lastTrackSeq = -1;
  let unlocked = false;
  let scrubbing = false;
  let lyrics = [];
  let lyricsTrackKey = '';
  let activeLyricIdx = -1;

  function fmtMs(ms) {
    const s = Math.max(0, Math.floor((ms || 0) / 1000));
    const m = Math.floor(s / 60);
    return `${m}:${String(s % 60).padStart(2, '0')}`;
  }

  function coverUrl(url) {
    if (!url) return '';
    return `/api/cover?url=${encodeURIComponent(url)}`;
  }

  function showToast(msg) {
    const el = $('toast');
    el.textContent = msg;
    el.hidden = false;
    clearTimeout(showToast._t);
    showToast._t = setTimeout(() => { el.hidden = true; }, 3000);
  }

  function unlockAudioGesture() {
    if (unlocked) return;
    try {
      const Ctx = window.AudioContext || window.webkitAudioContext;
      if (Ctx) {
        const ctx = new Ctx();
        if (ctx.state === 'suspended') ctx.resume().catch(() => {});
      }
      if (!audio.src) {
        audio.muted = true;
        audio.play().catch(() => {});
        audio.pause();
        audio.muted = false;
      }
      unlocked = true;
    } catch {}
  }

  async function postRemote(action, body = {}) {
    const res = await fetch(`/api/remote/${action}`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-YPM-Client-Id': clientId,
      },
      body: JSON.stringify({ ...body, clientId }),
    });
    if (!res.ok) {
      const j = await res.json().catch(() => ({}));
      throw new Error(j.error || `HTTP ${res.status}`);
    }
    return res.json();
  }

  function sendWs(msg) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(JSON.stringify(msg));
    }
  }

  function connectWs() {
    if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) return;
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    ws = new WebSocket(`${proto}//${location.host}/api/ws`);

    ws.addEventListener('open', () => {
      $('conn-dot').classList.add('online');
      sendWs({
        type: 'hello',
        clientId,
        name: defaultDeviceName(),
        kind: detectKind(),
        canPlayAudio: true,
      });
    });

    ws.addEventListener('message', (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === 'state') {
          onState(msg.data);
        } else if (msg.type === 'position') {
          if (!activeRemote && !scrubbing && state) {
            state.posMs = msg.posMs;
            if (msg.durMs > 0) state.durMs = msg.durMs;
            updateProgress(msg.posMs, msg.durMs || state.durMs);
          }
        } else if (msg.type === 'output_activate') {
          activeRemote = true;
          generation = msg.generation;
          syncBrowserAudio(msg.track, msg.posMs, msg.playing, msg.volume, msg.muted, msg.trackSeq, true);
        } else if (msg.type === 'output_yield') {
          activeRemote = false;
          audio.pause();
        } else if (msg.type === 'toast' && msg.message) {
          showToast(msg.message);
        }
      } catch {}
    });

    ws.addEventListener('close', () => {
      $('conn-dot').classList.remove('online');
      setTimeout(connectWs, 1500);
    });
  }

  function onState(next) {
    state = next;
    const isMe = next.output && next.output.activeDeviceId === clientId;
    if (isMe) {
      activeRemote = true;
      generation = next.output.generation;
      syncBrowserAudio(next.track, next.posMs, next.playing, next.volume, next.muted, next.trackSeq, false);
    } else if (activeRemote) {
      activeRemote = false;
      audio.pause();
    }
    renderState();
  }

  function syncBrowserAudio(track, posMs, playing, volume, muted, trackSeq, forceSeek) {
    audio.volume = volume ?? 1;
    audio.muted = !!muted;

    if (!track || !track.id) {
      loadedKey = '';
      audio.pause();
      audio.removeAttribute('src');
      audio.load();
      return;
    }

    const key = `${track.source || ''}:${track.id}`;
    const changed = key !== loadedKey;
    const explicitSeek = trackSeq !== lastTrackSeq;
    lastTrackSeq = trackSeq;

    if (changed) {
      loadedKey = key;
      audio.src = `/api/stream?source=${encodeURIComponent(track.source || '')}&id=${encodeURIComponent(track.id)}`;
      const startSec = (posMs || 0) / 1000;
      const start = () => {
        if (startSec > 0.4 && Number.isFinite(audio.duration)) {
          audio.currentTime = Math.min(startSec, audio.duration);
        }
        if (playing) {
          audio.play().catch(() => showToast('Tap play to allow audio on this phone'));
        }
      };
      if (audio.readyState >= 1) start();
      else audio.addEventListener('loadedmetadata', start, { once: true });
    } else {
      if ((forceSeek || explicitSeek) && Math.abs(audio.currentTime * 1000 - posMs) > 900) {
        audio.currentTime = posMs / 1000;
      }
      if (playing && audio.paused) {
        audio.play().catch(() => {});
      } else if (!playing && !audio.paused) {
        audio.pause();
      }
    }

    if ('mediaSession' in navigator) {
      const art = track.album?.imageUrl ? coverUrl(track.album.imageUrl) : '';
      navigator.mediaSession.metadata = new MediaMetadata({
        title: track.name || '',
        artist: (track.artists || []).map((a) => a.name).join(', '),
        album: track.album?.name || '',
        artwork: art ? [{ src: art }] : [],
      });
      navigator.mediaSession.playbackState = playing ? 'playing' : 'paused';
      navigator.mediaSession.setActionHandler('play', () => postRemote('play'));
      navigator.mediaSession.setActionHandler('pause', () => postRemote('pause'));
      navigator.mediaSession.setActionHandler('previoustrack', () => postRemote('prev'));
      navigator.mediaSession.setActionHandler('nexttrack', () => postRemote('next'));
      navigator.mediaSession.setActionHandler('seekto', (d) => {
        if (typeof d.seekTime === 'number') postRemote('seek', { seconds: d.seekTime });
      });
    }
  }

  audio.addEventListener('ended', () => {
    if (!activeRemote) return;
    sendWs({ type: 'report_ended', generation, trackKey: loadedKey });
  });

  audio.addEventListener('error', () => {
    if (!activeRemote || !loadedKey) return;
    sendWs({
      type: 'report_error',
      generation,
      message: audio.error?.message || 'Phone audio playback error',
    });
  });

  setInterval(() => {
    if (!activeRemote || audio.paused || !loadedKey) return;
    const posMs = Math.round((audio.currentTime || 0) * 1000);
    const durMs = Number.isFinite(audio.duration) ? Math.round(audio.duration * 1000) : (state?.durMs || 0);
    if (!scrubbing) updateProgress(posMs, durMs);
    sendWs({ type: 'report_position', generation, posMs, durMs, playing: true });
  }, 500);

  function renderState() {
    if (!state) return;
    const track = state.track;
    const cover = $('cover');
    const emptyCover = $('cover-empty');
    const bg = $('bg-blur');

    const imgUrl = track?.album?.imageUrl ? coverUrl(track.album.imageUrl) : '';
    if (imgUrl) {
      if (cover.dataset.url !== imgUrl) {
        cover.dataset.url = imgUrl;
        cover.src = imgUrl;
        bg.style.backgroundImage = `url("${imgUrl}")`;
      }
      cover.hidden = false;
      emptyCover.hidden = true;
    } else {
      cover.hidden = true;
      emptyCover.hidden = false;
      bg.style.backgroundImage = '';
    }

    $('track-title').textContent = track?.name || 'Nothing Playing';
    $('track-artist').textContent = track
      ? (track.artists || []).map((a) => a.name).join(', ')
      : 'Open YesPlayMusic on your desktop to start';

    $('icon-play').hidden = !!state.playing;
    $('icon-pause').hidden = !state.playing;

    $('btn-shuffle').classList.toggle('on', !!state.shuffle);
    $('btn-loop').classList.toggle('on', state.loopMode !== 'off');
    $('loop-one').hidden = state.loopMode !== 'one';

    $('icon-vol').hidden = !!state.muted;
    $('icon-mute').hidden = !state.muted;
    $('volume').value = String(state.volume ?? 1);

    if (!scrubbing) updateProgress(state.posMs, state.durMs);

    const devs = state.output?.devices || [];
    const activeDev = devs.find((d) => d.isActive);
    $('speaker-label').textContent = activeDev ? activeDev.name : 'Desktop';
    $('btn-speakers').classList.toggle('remote-active', activeDev && activeDev.id !== 'host');

    renderQueue();
    renderDeviceSheet();

    const key = track ? `${track.source || ''}:${track.id}` : '';
    if (key && key !== lyricsTrackKey) {
      loadLyrics(key);
    } else if (!key) {
      lyrics = [];
      lyricsTrackKey = '';
      renderLyrics();
    }
  }

  function updateProgress(posMs, durMs) {
    const dur = Math.max(0, durMs || 0);
    const pos = Math.max(0, Math.min(posMs || 0, dur || 1));
    $('time-pos').textContent = fmtMs(pos);
    $('time-dur').textContent = fmtMs(dur);
    const slider = $('seek');
    slider.max = String(dur || 1);
    slider.value = String(pos);
    highlightLyric(pos);
  }

  async function loadLyrics(expectedKey) {
    try {
      const res = await fetch('/api/remote/lyrics');
      if (!res.ok) return;
      const data = await res.json();
      lyricsTrackKey = data.trackKey || expectedKey;
      lyrics = data.parsed || [];
      activeLyricIdx = -1;
      renderLyrics();
    } catch {}
  }

  function renderLyrics() {
    const list = $('lyrics-list');
    list.innerHTML = '';
    if (!lyrics.length) {
      list.innerHTML = '<div class="empty-note">No lyrics available</div>';
      return;
    }
    lyrics.forEach((ln) => {
      const row = document.createElement('div');
      row.className = 'lyric-item';
      row.textContent = ln.text || '···';
      if (ln.translation) {
        const tr = document.createElement('div');
        tr.className = 'trans';
        tr.textContent = ln.translation;
        row.appendChild(tr);
      }
      row.addEventListener('click', () => postRemote('seek', { seconds: ln.start / 1000 }));
      list.appendChild(row);
    });
    highlightLyric(state?.posMs || 0);
  }

  function highlightLyric(posMs) {
    if (!lyrics.length) return;
    let idx = -1;
    for (let i = 0; i < lyrics.length; i++) {
      if (lyrics[i].start <= posMs) idx = i;
      else break;
    }
    if (idx === activeLyricIdx) return;
    const list = $('lyrics-list');
    if (activeLyricIdx >= 0 && list.children[activeLyricIdx]) {
      list.children[activeLyricIdx].classList.remove('active');
    }
    activeLyricIdx = idx;
    if (idx >= 0 && list.children[idx]) {
      const el = list.children[idx];
      el.classList.add('active');
      if ($('view-lyrics').classList.contains('active')) {
        el.scrollIntoView({ behavior: 'smooth', block: 'center' });
      }
    }
  }

  function renderQueue() {
    const list = $('queue-list');
    const q = state?.queue || [];
    $('queue-title').textContent = state?.queueName
      ? `${state.queueName} (${q.length})`
      : `Queue (${q.length})`;
    list.innerHTML = '';
    if (!q.length) {
      list.innerHTML = '<div class="empty-note">Queue is empty</div>';
      return;
    }
    q.forEach((t, i) => {
      const row = document.createElement('div');
      row.className = `q-row ${i === state.index ? 'active' : ''}`;
      const img = document.createElement('img');
      if (t.album?.imageUrl) img.src = coverUrl(t.album.imageUrl);
      img.loading = 'lazy';
      const meta = document.createElement('div');
      meta.className = 'q-meta';
      const title = document.createElement('div');
      title.className = 'q-title';
      title.textContent = t.name || '';
      const sub = document.createElement('div');
      sub.className = 'q-sub';
      sub.textContent = (t.artists || []).map((a) => a.name).join(', ');
      meta.append(title, sub);
      const del = document.createElement('button');
      del.className = 'q-del';
      del.type = 'button';
      del.textContent = '×';
      del.addEventListener('click', (e) => {
        e.stopPropagation();
        postRemote('removeQueueAt', { index: i });
      });
      row.addEventListener('click', () => postRemote('playQueueAt', { index: i }));
      row.append(img, meta, del);
      list.appendChild(row);
    });
  }

  function renderDeviceSheet() {
    if ($('sheet-backdrop').hidden || !state) return;
    const list = $('device-list');
    const devs = state.output?.devices || [];
    list.innerHTML = '';
    devs.forEach((d) => {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `dev-item ${d.isActive ? 'active' : ''}`;
      const isMe = d.id === clientId;
      btn.innerHTML = `
        <div>
          <div class="dev-name">${escapeHtml(d.name)}${isMe ? ' (This phone)' : ''}</div>
          <div class="dev-sub">${d.isActive ? 'Currently playing' : (d.connected ? 'Tap to switch audio here' : 'Reconnecting...')}</div>
        </div>
        <div class="dev-badge">${d.isActive ? 'Active' : ''}</div>
      `;
      btn.addEventListener('click', () => {
        if (isMe) unlockAudioGesture();
        postRemote('transfer', { deviceId: d.id }).catch((e) => showToast(e.message));
        $('sheet-backdrop').hidden = true;
      });
      list.appendChild(btn);
    });
  }

  function escapeHtml(s) {
    return String(s).replace(/[&<>"']/g, (c) => ({
      '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
    })[c]);
  }

  // UI Listeners
  document.querySelectorAll('.seg-btn').forEach((btn) => {
    btn.addEventListener('click', () => {
      const tab = btn.dataset.tab;
      document.querySelectorAll('.seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
      document.querySelectorAll('.view').forEach((v) => v.classList.toggle('active', v.id === `view-${tab}`));
    });
  });

  $('btn-play').addEventListener('click', () => {
    if (activeRemote) unlockAudioGesture();
    postRemote('toggle').catch((e) => showToast(e.message));
  });
  $('btn-prev').addEventListener('click', () => postRemote('prev').catch(() => {}));
  $('btn-next').addEventListener('click', () => postRemote('next').catch(() => {}));
  $('btn-shuffle').addEventListener('click', () => postRemote('shuffle').catch(() => {}));
  $('btn-loop').addEventListener('click', () => postRemote('loop').catch(() => {}));
  $('btn-mute').addEventListener('click', () => postRemote('mute').catch(() => {}));
  $('btn-clear-queue').addEventListener('click', () => postRemote('clearQueue').catch(() => {}));

  $('seek').addEventListener('input', (e) => {
    scrubbing = true;
    $('time-pos').textContent = fmtMs(Number(e.target.value));
  });
  $('seek').addEventListener('change', (e) => {
    scrubbing = false;
    postRemote('seek', { seconds: Number(e.target.value) / 1000 }).catch(() => {});
  });

  $('volume').addEventListener('input', (e) => {
    postRemote('volume', { volume: Number(e.target.value) }).catch(() => {});
  });

  $('btn-speakers').addEventListener('click', () => {
    $('device-name-input').value = defaultDeviceName();
    $('sheet-backdrop').hidden = false;
    renderDeviceSheet();
  });
  $('btn-close-sheet').addEventListener('click', () => {
    $('sheet-backdrop').hidden = true;
  });
  $('sheet-backdrop').addEventListener('click', (e) => {
    if (e.target === $('sheet-backdrop')) $('sheet-backdrop').hidden = true;
  });

  $('btn-save-name').addEventListener('click', () => {
    const clean = $('device-name-input').value.trim();
    if (!clean) return;
    localStorage.setItem(DEVICE_NAME_KEY, clean);
    postRemote('renameDevice', { deviceId: clientId, name: clean })
      .then(() => showToast('Speaker name updated'))
      .catch((e) => showToast(e.message));
  });

  // Boot
  fetch('/api/bootstrap')
    .then((r) => (r.ok ? r.json() : null))
    .then((b) => { if (b?.playback) onState(b.playback); })
    .catch(() => {});
  connectWs();
})();
