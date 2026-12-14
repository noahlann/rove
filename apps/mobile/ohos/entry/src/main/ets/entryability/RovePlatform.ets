import { FlutterEngine, MethodCall, MethodCallHandler, MethodChannel, MethodResult } from '@ohos/flutter_ohos';
import { common, Want } from '@kit.AbilityKit';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { notificationManager } from '@kit.NotificationKit';
import { pushService } from '@kit.PushKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { wantAgent } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';

// Platform integration only. Agent state and event ordering remain in Rust.
export default class RovePlatform implements MethodCallHandler {
  private channel: MethodChannel;
  private context: common.UIAbilityContext;
  private launch: Map<string, string | number> | null = null;
  private pairing: string | null = null;
  private busy: boolean = false;
  private encoder: util.TextEncoder = new util.TextEncoder();

  constructor(engine: FlutterEngine, context: common.UIAbilityContext) {
    this.context = context;
    this.channel = new MethodChannel(engine.getDartExecutor().getBinaryMessenger(), 'com.lan.rove/platform');
    this.channel.setMethodCallHandler(this);
  }

  capture(want: Want): void {
    const fields = want.parameters;
    if (!fields) return;
    const pairing = fields['rove_emulator_pair'];
    if (typeof pairing === 'string' && /^[A-Za-z0-9_-]{1,768}$/.test(pairing)) {
      this.pairing = pairing;
      this.channel.invokeMethod('pairingAvailable', null);
      return;
    }
    const link = new Map<string, string | number>();
    const route = fields['rove_route'];
    const machine = fields['machine_id'];
    if (typeof route === 'string' && /^[a-f0-9]{32}$/.test(route) &&
      typeof machine === 'string' && machine.length > 0 && machine.length <= 256) {
      link.set('machine_id', machine);
      link.set('rove_route', route);
      this.launch = link;
      this.channel.invokeMethod('launchAvailable', null);
      return;
    }
    for (const key of ['machine_id', 'session_id', 'runtime_epoch', 'request_id']) {
      const value = fields[key];
      if (typeof value !== 'string' || value.length < 1 || value.length > 256) return;
      link.set(key, value);
    }
    const revision = fields['revision'];
    if (typeof revision !== 'number' || !Number.isInteger(revision) || revision < 1) return;
    link.set('revision', revision);
    this.launch = link;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method === 'consumePairing') {
      result.success(this.pairing);
      this.pairing = null;
      return;
    }
    if (call.method === 'hasLaunchRequest') {
      result.success(this.launch !== null);
      return;
    }
    if (call.method === 'consumeLaunchRequest') {
      result.success(this.launch);
      this.launch = null;
      return;
    }
    const interactive = ['scanPairing', 'pickAttachments', 'saveDownload',
      'requestNotificationPermission', 'openNotificationSettings'].includes(call.method);
    if (interactive && this.busy) { result.error('platform_busy', 'Another platform operation is active', null); return; }
    if (interactive) this.busy = true;
    this.handle(call, result).catch((error: BusinessError) => {
      result.error('platform_error', `${error.code}: ${error.message}`, null);
    }).finally(() => { if (interactive) this.busy = false; });
  }

  private attributes(call: MethodCall): asset.AssetMap {
    const attributes = new Map<asset.Tag, asset.Value>();
    let alias = 'com.lan.rove.connection.v1';
    if (call.method.endsWith('CredentialPage')) {
      const slot = call.argument('slot') as string;
      if (typeof slot !== 'string' || !/^[01]\.[0-9]+$/.test(slot)) throw new Error('Invalid page');
      alias += '.' + slot;
    }
    attributes.set(asset.Tag.ALIAS, this.encoder.encodeInto(alias));
    return attributes;
  }

  private async handle(call: MethodCall, result: MethodResult): Promise<void> {
    switch (call.method) {
      case 'scanPairing': {
        try {
          const code = await scanBarcode.startScanForResult(this.context,
            { scanTypes: [scanCore.ScanType.QR_CODE], enableAlbum: true });
          result.success(code.originalValue.length <= 512 ? code.originalValue : '');
        } catch (error) {
          const failure = error as BusinessError;
          if (failure.code === 1000500002) result.success(null);
          else result.error('scan_failed', `${failure.code}: ${failure.message}`, null);
        }
        break;
      }
      case 'toolSheets': {
        const prefs = preferences.getPreferencesSync(this.context, { name: 'rove_display' });
        const enabled = call.argument('enabled') as boolean | undefined;
        if (typeof enabled === 'boolean') {
          prefs.putSync('toolSheets', enabled);
          await prefs.flush();
        }
        result.success(prefs.getSync('toolSheets', false));
        break;
      }
      case 'localAlerts': {
        const prefs = preferences.getPreferencesSync(this.context, { name: 'rove_alerts' });
        const enabled = call.argument('enabled') as boolean | undefined;
        if (typeof enabled === 'boolean') {
          prefs.putSync('enabled', enabled);
          await prefs.flush();
          if (!enabled) await notificationManager.cancelAll();
        }
        result.success(prefs.getSync('enabled', false));
        break;
      }
      case 'localNotice': {
        const route = call.argument('route') as string;
        const machine = call.argument('machine') as string;
        const text = call.argument('text') as string;
        if (!/^[a-f0-9]{32}$/.test(route) || !/^[a-f0-9]{32}$/.test(machine)) {
          throw new Error('Invalid notice route');
        }
        const key = machine + ':' + route;
        let hash = 0;
        for (let i = 0; i < key.length; i++) {
          hash = (hash * 31 + key.charCodeAt(i)) | 0;
        }
        const id = (hash & 0x3fffffff) + 1;
        if (call.argument('cancel') === true) {
          await notificationManager.cancel(id);
        } else {
          const target: Want = {
            bundleName: this.context.abilityInfo.bundleName,
            abilityName: this.context.abilityInfo.name,
            parameters: { machine_id: machine, rove_route: route }
          };
          const agent = await wantAgent.getWantAgent({
            wants: [target], operationType: wantAgent.OperationType.START_ABILITY,
            requestCode: id, wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
          });
          const muted = call.argument('sound') === false;
          const request: notificationManager.NotificationRequest = {
            id: id, wantAgent: agent, isAlertOnce: true, tapDismissed: true,
            notificationSlotType: muted && deviceInfo.sdkApiVersion < 23
              ? notificationManager.SlotType.CONTENT_INFORMATION : notificationManager.SlotType.SERVICE_INFORMATION,
            deliveryTime: Date.now(), autoDeletedTime: Date.now() + 600000,
            content: { notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
              normal: { title: 'Rove', text: text } }
          };
          if (muted && deviceInfo.sdkApiVersion >= 23) {
            // NotificationFlagStatus.TYPE_CLOSE; the SDK only exposes this type through NotificationRequest.
            request.notificationFlags = { soundEnabled: 2 };
          }
          await notificationManager.publish(request);
        }
        result.success(null);
        break;
      }
      case 'storeCredentialPage':
      case 'storeDeviceCredential': {
        const value = call.argument('value') as string;
        if (typeof value !== 'string') throw new Error('Missing credential');
        const secret = this.encoder.encodeInto(value);
        if (secret.byteLength > 8192) throw new Error('Credential exceeds 8 KiB');
        const attributes = this.attributes(call);
        attributes.set(asset.Tag.SECRET, secret);
        attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
        attributes.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
        await asset.add(attributes);
        result.success(null);
        break;
      }
      case 'readCredentialPage':
      case 'readDeviceCredential': {
        const attributes = this.attributes(call);
        attributes.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
        attributes.set(asset.Tag.RETURN_LIMIT, 1);
        try {
          const values = await asset.query(attributes);
          const bytes = values.length > 0 ? values[0].get(asset.Tag.SECRET) : undefined;
          result.success(bytes instanceof Uint8Array ? util.TextDecoder.create('utf-8').decodeWithStream(bytes) : null);
        } catch (error) {
          const failure = error as BusinessError;
          if (failure.code !== asset.ErrorCode.NOT_FOUND) throw new Error(`${failure.code}: ${failure.message}`);
          result.success(null);
        }
        break;
      }
      case 'deleteCredentialPage':
      case 'deleteDeviceCredential': {
        try { await asset.remove(this.attributes(call)); } catch (error) {
          const failure = error as BusinessError;
          if (failure.code !== asset.ErrorCode.NOT_FOUND) throw new Error(`${failure.code}: ${failure.message}`);
        }
        result.success(null);
        break;
      }
      case 'requestNotificationPermission':
        await notificationManager.requestEnableNotification(this.context);
        result.success(await notificationManager.isNotificationEnabled());
        break;
      case 'notificationEnabled':
        result.success(await notificationManager.isNotificationEnabled());
        break;
      case 'notificationPresentation': {
        const presentation = new Map<string, boolean>();
        presentation.set('pushSupported', true);
        if (deviceInfo.sdkApiVersion >= 20) {
          const setting = await notificationManager.getNotificationSetting();
          presentation.set('sound', setting.soundEnabled);
          if (deviceInfo.sdkApiVersion >= 26 && setting.bannerEnabled !== undefined) {
            presentation.set('banner', setting.bannerEnabled);
          }
        }
        result.success(presentation);
        break;
      }
      case 'openNotificationSettings':
        if (deviceInfo.sdkApiVersion >= 26) {
          await notificationManager.openNotificationSettingsWithResult(this.context);
        } else {
          await notificationManager.openNotificationSettings(this.context);
        }
        result.success(null);
        break;
      case 'registerPush':
        result.success(await pushService.getToken());
        break;
      case 'pickAttachments': {
        const limit = call.argument('limit') as number;
        if (!Number.isInteger(limit) || limit < 1 || limit > 4) throw new Error('Invalid attachment limit');
        let uris: Array<string>;
        if (call.argument('photosOnly') === true) {
          const options = new photoAccessHelper.PhotoSelectOptions();
          options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
          options.maxSelectNumber = limit;
          options.isSearchSupported = true;
          options.isPhotoTakingSupported = true;
          uris = (await new photoAccessHelper.PhotoViewPicker().select(options)).photoUris;
        } else {
          const options = new picker.DocumentSelectOptions();
          options.maxSelectNumber = limit;
          uris = await new picker.DocumentViewPicker(this.context).select(options);
        }
        if (uris.length > limit) throw new Error('Too many attachments');
        const files = new Array<Map<string, string | Uint8Array>>();
        for (const uri of uris) {
          const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
          try {
            const size = (await fileIo.stat(file.fd)).size;
            if (size > 10485760) throw new Error('Attachment exceeds 10 MiB');
            const content = new Uint8Array(size);
            let received = 0;
            while (received < size) {
              const block = new ArrayBuffer(Math.min(65536, size - received));
              const count = await fileIo.read(file.fd, block);
              if (count <= 0) throw new Error('Attachment changed during reading');
              content.set(new Uint8Array(block, 0, count), received);
              received += count;
            }
            const name = new fileUri.FileUri(uri).name;
            const item = new Map<string, string | Uint8Array>();
            item.set('name', name);
            item.set('bytes', content);
            item.set('mime', /\.(png|jpe?g|gif|webp)$/i.test(name) ? 'image/' + name.split('.').pop() : 'application/octet-stream');
            files.push(item);
          } finally { await fileIo.close(file); }
        }
        result.success(files);
        break;
      }
      case 'saveDownload': {
        const value = call.argument('bytes') as Uint8Array;
        const name = call.argument('name') as string;
        if (!(value instanceof Uint8Array) || value.byteLength > 10485760 || typeof name !== 'string') throw new Error('Invalid download');
        const options = new picker.DocumentSaveOptions();
        options.newFileNames = [name.replace(/[\\/]/g, '_').substring(0, 200)];
        const paths = await new picker.DocumentViewPicker(this.context).save(options);
        if (paths.length > 0) {
          const file = await fileIo.open(paths[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
          try {
            let offset = 0;
            while (offset < value.byteLength) {
              const block = value.slice(offset, Math.min(offset + 65536, value.byteLength));
              const count = await fileIo.write(file.fd, block.buffer);
              if (count <= 0) throw new Error('Download write failed');
              offset += count;
            }
          } finally { await fileIo.close(file); }
        }
        result.success(null);
        break;
      }
      default: result.notImplemented();
    }
  }

  tokenChanged(): void { this.channel.invokeMethod('pushTokenChanged', null); }
  close(): void { this.channel.setMethodCallHandler(null); }
}
