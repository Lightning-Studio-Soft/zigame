// The AudioWorklet processor a zigame web build plays its sound through (docs/WEB.md -> "Sound").
//
// The page (web/zigame.js, `connectAudio`) pulls the engine's mix out of the game module once per
// animation frame — exactly as much as keeps its lead ahead of the audio clock — and posts it here
// as interleaved stereo Float32Array blocks, transferred rather than copied. This plays them in
// order, 128 frames a render quantum, and outputs SILENCE when it has none: an underrun is counted,
// never filled by repeating the last block (a glitch loop is worse than a gap).
//
// Every `reportEvery` quanta it tells the page where it is — the context frame it reached, the
// frames still queued and the last block it received, from which the page works out its lead
// exactly — and what it has played: blocks received and finished, frames, the frames of silence it
// had to output, underruns, and the RMS and peak of everything it output since the last report
// (`rmsPlayed` is the RMS of every block frame since the start). A check reads those numbers.
//
// Loaded with `context.audioWorklet.addModule(<this file>)`; registered as "zigame-mix".

/** The name the page creates its AudioWorkletNode with (`audioProcessorName` in zigame.js). */
export const processorName = "zigame-mix";

/** Quanta between two reports: 8 x 128 frames, ~21 ms at 48 kHz. */
export const reportEveryQuanta = 8;

/** Plays the page's blocks; see the top of this file. */
export class ZigameMixProcessor extends AudioWorkletProcessor {
  constructor(options) {
    super();
    const settings = options?.processorOptions ?? {};
    this.channels = settings.channels ?? 2;
    this.reportEvery = settings.reportEvery ?? reportEveryQuanta;
    /** Blocks waiting, oldest first: `{ samples, frames }`. */
    this.queue = [];
    /** Frames of `queue[0]` already played. */
    this.offset = 0;
    /** Frames waiting in the whole queue. */
    this.queued = 0;
    /** The sequence number of the last block received (-1: none yet). */
    this.seq = -1;
    this.quanta = 0;
    this.stats = { received: 0, played: 0, frames: 0, silent: 0, underruns: 0, energy: 0, energySamples: 0 };
    this.window = { sum: 0, count: 0, peak: 0 };
    this.port.onmessage = (event) => this.receive(event.data);
  }

  /** A message from the page: `{ type: "block", seq, samples }` or `{ type: "clear" }`. */
  receive(message) {
    if (message?.type === "block") {
      const frames = Math.floor(message.samples.length / this.channels);
      this.seq = message.seq;
      if (frames === 0) return;
      this.queue.push({ samples: message.samples, frames });
      this.queued += frames;
      this.stats.received++;
    } else if (message?.type === "clear") {
      this.queue = [];
      this.offset = 0;
      this.queued = 0;
    }
  }

  process(inputs, outputs) {
    const output = outputs[0];
    if (!output || output.length === 0) return true;
    const length = output[0].length;
    let at = 0;
    while (at < length && this.queue.length > 0) {
      const head = this.queue[0];
      const take = Math.min(length - at, head.frames - this.offset);
      for (let channel = 0; channel < output.length; channel++) {
        const out = output[channel];
        const source = Math.min(channel, this.channels - 1);
        for (let frame = 0; frame < take; frame++) {
          const sample = head.samples[(this.offset + frame) * this.channels + source];
          out[at + frame] = sample;
          this.stats.energy += sample * sample;
        }
      }
      this.stats.energySamples += take * output.length;
      at += take;
      this.offset += take;
      this.queued -= take;
      this.stats.frames += take;
      if (this.offset >= head.frames) {
        this.queue.shift();
        this.offset = 0;
        this.stats.played++;
      }
    }
    if (at < length) {
      for (const out of output) out.fill(0, at);
      this.stats.silent += length - at;
      // Silence before the first block is not an underrun: nothing was due yet.
      if (this.stats.received > 0) this.stats.underruns++;
    }
    for (const out of output) {
      for (let frame = 0; frame < length; frame++) {
        const sample = out[frame];
        this.window.sum += sample * sample;
        if (Math.abs(sample) > this.window.peak) this.window.peak = Math.abs(sample);
      }
      this.window.count += length;
    }
    this.quanta++;
    if (this.quanta % this.reportEvery === 0) this.report(length);
    return true;
  }

  /** Tell the page where the queue ends and what has been played; start a new RMS window. */
  report(length) {
    this.port.postMessage({
      type: "report",
      // `currentFrame` is the first frame of the quantum just rendered (AudioWorkletGlobalScope).
      frame: currentFrame + length,
      queued: this.queued,
      seq: this.seq,
      received: this.stats.received,
      played: this.stats.played,
      frames: this.stats.frames,
      silent: this.stats.silent,
      underruns: this.stats.underruns,
      rms: this.window.count > 0 ? Math.sqrt(this.window.sum / this.window.count) : 0,
      peak: this.window.peak,
      rmsPlayed: this.stats.energySamples > 0 ? Math.sqrt(this.stats.energy / this.stats.energySamples) : 0,
    });
    this.window = { sum: 0, count: 0, peak: 0 };
  }
}

registerProcessor(processorName, ZigameMixProcessor);
