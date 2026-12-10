// 把麦克风的原始 PCM 采样逐块送回主线程，不做任何处理。
class Rec extends AudioWorkletProcessor {
  process(inputs) {
    const ch = inputs[0] && inputs[0][0];
    if (ch) this.port.postMessage(ch.slice(0));
    return true;
  }
}
registerProcessor('rec', Rec);
