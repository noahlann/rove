import { FlutterEngine, MethodCall, MethodCallHandler, MethodChannel, MethodResult } from '@ohos/flutter_ohos';
import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { speechRecognizer, textToSpeech } from '@kit.CoreSpeechKit';
import { BusinessError } from '@kit.BasicServicesKit';

const MAX_PCM = 60 * 32000;

export default class Voice implements MethodCallHandler {
  private channel: MethodChannel;
  private context: common.UIAbilityContext;
  private session: string = '';
  private pcm: Uint8Array = new Uint8Array(0);
  private used: number = 0;
  private sent: number = 0;
  private finalText: string = '';
  private interim: string = '';
  private ready: boolean = false;
  private cap?: audio.AudioCapturer;
  private recognizer?: speechRecognizer.SpeechRecognitionEngine;
  private speaker?: textToSpeech.TextToSpeechEngine;
  private timer: number = -1;
  private finishing?: () => void;

  constructor(engine: FlutterEngine, context: common.UIAbilityContext) {
    this.context = context;
    this.channel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), 'com.lan.rove/voice');
    this.channel.setMethodCallHandler(this);
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    const id = call.argument('id') as string;
    this.handle(id, call, result).catch((e: BusinessError) => {
      if (id === this.session) this.cancel();
      result.error('voice', e.message, null);
    });
  }

  private async handle(id: string, call: MethodCall, result: MethodResult): Promise<void> {
    switch (call.method) {
      case 'capabilities':
        result.success('harmony');
        return;
      case 'cancel':
        if (this.session === id) this.cancel();
        result.success(null);
        return;
      case 'start':
        this.cancel();
        this.session = id;
        await this.start(id);
        result.success(null);
        return;
      case 'finish':
        if (this.session !== id) throw new Error('录音已取消');
        await this.finish(id, result);
        return;
      case 'speak':
        this.cancel();
        this.session = id;
        await this.speak(id, call.argument('text') as string);
        result.success(null);
        return;
      default: result.notImplemented();
    }
  }

  private event(name: string, id: string, text: string = ''): void {
    if (this.session !== id) return;
    const args = new Map<string,string>();
    args.set('id', id);
    args.set('text', text);
    this.channel.invokeMethod(name, args);
  }

  private async start(id: string): Promise<void> {
    const permission = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(
      this.context, ['ohos.permission.MICROPHONE']);
    if (permission.authResults[0] !== 0) throw new Error('未允许使用麦克风，请在系统设置中授权');
    if (this.session !== id) throw new Error('录音已取消');
    this.pcm = new Uint8Array(MAX_PCM);
    this.used = this.sent = 0;
    this.finalText = this.interim = '';
    try {
      const engine = await speechRecognizer.createEngine({ language: 'zh-CN', online: 1,
        extraParams: { 'recognizerMode': 'long', 'sysGeneralLexicon':
          ['Codex', 'Claude', 'Grok', 'Gemini', 'GitHub', 'Flutter', 'Rust', '鸿蒙', '代码', 'Rove'] } });
      if (id !== this.session) { engine.shutdown(); return; }
      this.recognizer = engine;
      engine.setListener({
        onStart: (key: string, message: string) => { if (key === this.session) this.ready = true; },
        onEvent: (key: string, code: number, message: string) => {},
        onResult: (key: string, part: speechRecognizer.SpeechRecognitionResult) => {
          if (key !== this.session) return;
          if (part.isFinal) {
            this.finalText = (this.finalText + part.result).slice(0,8192);
            this.interim = '';
          } else this.interim = part.result.slice(0,8192);
          this.event('partial', key, this.finalText + this.interim);
        },
        onComplete: (key: string, message: string) => {
          if (key !== this.session) return;
          this.ready = false;
          this.finishing?.();
        },
        onError: (key: string, code: number, message: string) => {
          if (key !== this.session) return;
          this.ready = false;
          this.event('warning', key, '本机识别中断：' + code);
          this.finishing?.();
        }
      });
      engine.startListening({sessionId: id, audioInfo: {
        audioType: 'pcm', sampleRate: 16000, soundChannel: 1, sampleBit: 16
      }});
    } catch (e) { this.event('warning', id, '本机离线识别不可用'); }
    if (this.session !== id) return;
    const mic = await audio.createAudioCapturer({
      streamInfo: { samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
        channels: audio.AudioChannel.CHANNEL_1, sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW },
      capturerInfo: { source: audio.SourceType.SOURCE_TYPE_MIC, capturerFlags: 0 }
    });
    if (this.session !== id) { await mic.release(); return; }
    this.cap = mic;
    mic.on('readData', (data: ArrayBuffer) => {
      if (this.session !== id || this.cap !== mic || this.used >= MAX_PCM) return;
      const count = Math.min(MAX_PCM - this.used, data.byteLength);
      this.pcm.set(new Uint8Array(data,0,count),this.used);
      this.used += count;
      if (this.ready) {
        try {
          while (this.used - this.sent >= 640) {
            this.recognizer?.writeAudio(id, this.pcm.slice(this.sent, this.sent + 640));
            this.sent += 640;
          }
        } catch (e) {
          this.ready = false;
          this.event('warning', id, '本机识别中断');
        }
      }
    });
    await mic.start();
    if (this.session === id) this.timer = setTimeout(() => {
      this.releaseMic();
      this.event('end', id);
    }, 60000);
  }

  private releaseMic(): void {
    clearTimeout(this.timer);
    const mic = this.cap;
    this.cap = undefined;
    if (mic) {
      mic.off('readData');
      mic.release().catch(() => {});
    }
  }

  private async finish(id: string, result: MethodResult): Promise<void> {
    this.releaseMic();
    if (this.ready && this.recognizer) {
      const complete = new Promise<void>((resolve) => { this.finishing = resolve; });
      try {
        this.recognizer.finish(id);
        await Promise.race([complete, new Promise<void>((resolve) => { setTimeout(resolve, 1800); })]);
      } catch (e) { this.event('warning', id, '本机识别结果可能不完整'); }
    }
    if (this.session !== id) throw new Error('录音已取消');
    const out = new Map<string, string | Uint8Array>();
    out.set('text', this.finalText + this.interim);
    out.set('pcm', this.pcm.slice(0, this.used));
    this.cancel();
    result.success(out);
  }

  private async speak(id: string, text: string): Promise<void> {
    const engine = await textToSpeech.createEngine({language:'zh-CN', person:13, online:1});
    if (this.session !== id) { engine.shutdown(); return; }
    this.speaker = engine;
    engine.setListener({
      onStart: (key: string, response: textToSpeech.StartResponse) => {},
      onStop: (key: string, response: textToSpeech.StopResponse) => { this.event('spoken', id); },
      onComplete: (key: string, response: textToSpeech.CompleteResponse) => { this.event('spoken', id); },
      onError: (key: string, code: number, message: string) => { this.event('spoken', id, '朗读失败：' + code); }
    });
    engine.speak(text,{requestId:id});
  }

  cancel(): void {
    const previous = this.session;
    this.session = '';
    this.finishing?.();
    this.finishing = undefined;
    this.releaseMic();
    this.ready = false;
    this.pcm = new Uint8Array(0);
    this.finalText = this.interim = '';
    try { if (this.recognizer?.isBusy()) this.recognizer.cancel(previous); } catch (e) {}
    try { this.recognizer?.shutdown(); } catch (e) {}
    this.recognizer = undefined;
    try { this.speaker?.stop(); } catch (e) {}
    try { this.speaker?.shutdown(); } catch (e) {}
    this.speaker = undefined;
  }

  close(): void {
    this.cancel();
    this.channel.setMethodCallHandler(null);
  }
}
