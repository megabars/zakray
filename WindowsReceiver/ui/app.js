const $ = id => document.getElementById(id);
const token = location.hash.slice(1) || sessionStorage.receiverToken;
if (location.hash) {
  sessionStorage.receiverToken = token;
  history.replaceState(null, '', location.pathname);
}
const headers = {Authorization: 'Bearer ' + token};
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
let activeID = '', playback = null, localError = '', quitting = false;

async function api(path, method = 'GET', signal) {
  const res = await fetch('/api/' + path, {headers, method, signal, cache:'no-store'});
  if (!res.ok) throw new Error((await res.text()).trim() || 'Приёмник недоступен');
  return res;
}

function render(s) {
  const pending = s.phase === 'pending';
  $('status').textContent = ({
    handshake: 'Устанавливаем защищённое соединение…',
    pending: 'Запрос от ' + s.ip,
    decided: 'Проверяем подтверждение…',
    streaming: 'Подключено. Ожидаем кадр с Mac…'
  })[s.phase] || (s.listening ? 'Введите IP этого ПК на Mac.' : 'Приёмник готов.');
  $('addresses').textContent = s.listening ? (s.addresses || []).join('   ·   ') : '';
  $('pairing').hidden = $('approve').hidden = $('reject').hidden = !pending;
  $('code').textContent = pending ? s.code : '';
  $('listen').hidden = s.listening || !window.VideoDecoder;
  $('stop').hidden = !s.listening;
  $('error').textContent = localError || s.error || '';
}

function resetVideo() {
  if (playback) playback.abort();
  playback = null;
  $('screen').hidden = true;
  $('setup').hidden = false;
  if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
}

// The network can split a packet at any byte, or coalesce many packets in one read.
function packetReader(reader) {
  let chunk = new Uint8Array(), offset = 0;
  return async length => {
    const result = new Uint8Array(length);
    for (let done = 0; done < length;) {
      if (offset === chunk.length) {
        const next = await reader.read();
        if (next.done) throw new Error('Видеопоток завершён');
        chunk = next.value;
        offset = 0;
      }
      const take = Math.min(length - done, chunk.length - offset);
      result.set(chunk.subarray(offset, offset + take), done);
      offset += take;
      done += take;
    }
    return result;
  };
}

function codecFromSPS(data) {
  for (let i = 0; i + 6 < data.length; i++) {
    if (data[i] === 0 && data[i+1] === 0 && data[i+2] === 1 && (data[i+3] & 31) === 7) {
      return 'avc1.' + Array.from(data.subarray(i+4,i+7), n => n.toString(16).padStart(2,'0')).join('');
    }
  }
  throw new Error('Первый ключевой кадр H.264 не содержит SPS');
}

async function play(id, controller) {
  const signal = controller.signal;
  let decoder, decoderError;
  try {
    const res = await api('video?id=' + id, 'GET', signal);
    const read = packetReader(res.body.getReader());
    const canvas = $('canvas'), ctx = canvas.getContext('2d', {alpha:false});
    decoder = new VideoDecoder({
      output(frame) {
        try {
          if (signal.aborted) return;
          if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
            canvas.width = frame.displayWidth;
            canvas.height = frame.displayHeight;
          }
          ctx.drawImage(frame, 0, 0, canvas.width, canvas.height);
          $('screen').hidden = false;
          $('setup').hidden = true;
        } finally { frame.close(); }
      },
      error(err) {
        decoderError = err;
        controller.abort();
      }
    });
    let timestamp = 0;
    while (!signal.aborted) {
      const size = new DataView((await read(4)).buffer).getUint32(0);
      if (size < 5 || size > 8 * 1024 * 1024) throw new Error('Неверный размер кадра');
      const packet = await read(size);
      const key = packet[0] === 1, data = packet.subarray(1);
      if (decoder.state === 'unconfigured') {
        if (!key) throw new Error('Ожидался ключевой кадр');
        const config = {codec:codecFromSPS(data), optimizeForLatency:true};
        if (!(await VideoDecoder.isConfigSupported(config)).supported) {
          throw new Error('Декодер H.264 недоступен в этом браузере');
        }
        decoder.configure(config);
      }
      while (decoder.decodeQueueSize >= 4 && !signal.aborted) await sleep(4);
      if (!signal.aborted) decoder.decode(new EncodedVideoChunk({
        type:key ? 'key' : 'delta', timestamp:timestamp++, data
      }));
    }
    if (decoderError) throw decoderError;
  } catch (err) {
    if (decoderError || !signal.aborted) {
      localError = 'Приём видео: ' + (decoderError || err).message;
      await api('disconnect?id=' + id, 'POST').catch(() => {});
    }
  } finally {
    controller.abort();
    if (decoder && decoder.state !== 'closed') decoder.close();
    if (playback === controller) resetVideo();
  }
}

async function tick() {
  const state = await (await api('state')).json();
  if (activeID !== state.id) {
    resetVideo();
    activeID = state.id;
    if (activeID) localError = '';
  }
  if (state.phase === 'streaming' && !playback) {
    playback = new AbortController();
    void play(activeID, playback);
  }
  render(state);
}

async function action(cmd, session = false) {
  try {
    localError = '';
    await api(cmd + (session ? '?id=' + activeID : ''), 'POST');
  } catch (err) { $('error').textContent = localError = err.message; }
}
$('listen').onclick = () => action('start');
$('stop').onclick = () => action('stop');
$('approve').onclick = () => action('approve', true);
$('reject').onclick = () => action('reject', true);
$('disconnect').onclick = () => action('disconnect', true);
$('quit').onclick = async () => {
  quitting = true;
  resetVideo();
  await action('quit');
  window.close();
  $('status').textContent = 'Приёмник закрыт. Окно можно закрыть.';
  for (const button of document.querySelectorAll('button')) button.disabled = true;
};
async function fullscreen() {
  try {
    if (document.fullscreenElement) await document.exitFullscreen();
    else await $('screen').requestFullscreen();
  } catch (err) { $('error').textContent = err.message; }
}
$('canvas').ondblclick = $('full').onclick = fullscreen;

async function main() {
  const lease = (await api('window')).body.getReader();
  // Consuming tiny keepalives holds one local connection until the window closes.
  void (async () => { while (!(await lease.read()).done) {} })().catch(() => {});
  if (!window.VideoDecoder) localError = 'Для вывода видео откройте приёмник в современном Microsoft Edge с поддержкой WebCodecs.';
  while (!quitting) {
    try { await tick(); } catch (err) { resetVideo(); $('error').textContent = err.message; }
    await sleep(400);
  }
}
main().catch(err => { $('error').textContent = err.message; });
