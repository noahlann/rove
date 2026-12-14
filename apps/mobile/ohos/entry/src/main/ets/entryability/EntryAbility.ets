
import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { Want, AbilityConstant } from '@kit.AbilityKit';
import RovePlatform from './RovePlatform';
import Voice from './Voice';
import { pushService } from '@kit.PushKit';

export default class EntryAbility extends FlutterAbility {
  private platform: RovePlatform | null = null;
  private voice: Voice | null = null;
  private pendingRoveWant: Want | null = null;

  onCreate(want: Want, params: AbilityConstant.LaunchParam): void {
    this.pendingRoveWant = want;
    super.onCreate(want, params);
    try {
      pushService.on('tokenUpdate', this, (_token: string) => this.platform?.tokenChanged());
    } catch (error) {
      console.warn('Rove: token update listener unavailable; refresh on resume');
    }
  }

  onNewWant(want: Want, params: AbilityConstant.LaunchParam): void {
    super.onNewWant(want, params);
    if (this.platform) this.platform.capture(want);
    else this.pendingRoveWant = want;
  }

  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    GeneratedPluginRegistrant.registerWith(flutterEngine)
    this.platform = new RovePlatform(flutterEngine, this.context);
    this.voice = new Voice(flutterEngine, this.context);
    if (this.pendingRoveWant) this.platform.capture(this.pendingRoveWant);
    this.pendingRoveWant = null;
  }

  onBackground(): void {
    this.voice?.cancel();
    super.onBackground();
  }

  onDestroy(): void {
    this.voice?.close();
    this.voice = null;
    try { pushService.off('tokenUpdate'); } catch (error) {
      console.warn('Rove: no token update listener');
    }
    this.platform?.close();
    this.platform = null;
    super.onDestroy();
  }
}
