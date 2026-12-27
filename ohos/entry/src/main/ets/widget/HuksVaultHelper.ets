import common from '@ohos.app.ability.common';
import { huks } from '@kit.UniversalKeystoreKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import preferences from '@ohos.data.preferences';
import hilog from '@ohos.hilog';

const DOMAIN = 0x0000;
const TAG = 'HelechronHuksVault';
const HUKS_KEY_ALIAS = 'helechron_huks_aes256_v1';
const VAULT_PREFS_NAME = 'helechron_vault_prefs';
const WRAPPED_VAULT_KEY = 'wrapped_vault_key_v1';
const ENCRYPTED_PREFIX = 'huks_v1:';
const GCM_AAD = 'helechron_vault_v1';
const GCM_NONCE_LEN = 12;
const GCM_TAG_LEN = 16;

/// 基于 HarmonyOS Universal Keystore (HUKS) 的 AES-256-GCM 加解密与安全主密钥管理工具。
///
/// 主密钥保存在系统 HUKS 硬件/TEE 密钥库中且不可导出，用于保护：
/// 1. Flutter 侧 Hive 安全存储 Box (`celechron_secure_store_enc`) 的 32 字节数据加密密钥；
/// 2. 鸿蒙原生桌面小组件所需的 `zjuPasswordEnc` 加密凭据。
export class HuksVaultHelper {
  private static readonly base64 = new util.Base64Helper();
  private static readonly encoder = new util.TextEncoder();
  private static readonly decoder = util.TextDecoder.create('utf-8');

  private static async ensureMasterKey(): Promise<void> {
    const emptyOpts: huks.HuksOptions = { properties: [] };
    try {
      const exists = await huks.isKeyItemExist(HUKS_KEY_ALIAS, emptyOpts);
      if (exists) {
        return;
      }
    } catch (_) {
      // 不存在或检查失败时继续尝试创建
    }

    const genProperties: Array<huks.HuksParam> = [
      {
        tag: huks.HuksTag.HUKS_TAG_ALGORITHM,
        value: huks.HuksKeyAlg.HUKS_ALG_AES
      },
      {
        tag: huks.HuksTag.HUKS_TAG_KEY_SIZE,
        value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256
      },
      {
        tag: huks.HuksTag.HUKS_TAG_PURPOSE,
        value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT | huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT
      },
      {
        tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE,
        value: huks.HuksCipherMode.HUKS_MODE_GCM
      },
      {
        tag: huks.HuksTag.HUKS_TAG_PADDING,
        value: huks.HuksKeyPadding.HUKS_PADDING_NONE
      }
    ];
    await huks.generateKeyItem(HUKS_KEY_ALIAS, { properties: genProperties });
  }

  private static async generateRandomBytes(len: number): Promise<Uint8Array> {
    const rand = cryptoFramework.createRandom();
    const blob = await rand.generateRandom(len);
    return blob.data;
  }

  static async encryptBytes(plain: Uint8Array): Promise<string> {
    await HuksVaultHelper.ensureMasterKey();
    const nonce = await HuksVaultHelper.generateRandomBytes(GCM_NONCE_LEN);
    const aad = HuksVaultHelper.encoder.encodeInto(GCM_AAD);

    const initProperties: Array<huks.HuksParam> = [
      {
        tag: huks.HuksTag.HUKS_TAG_ALGORITHM,
        value: huks.HuksKeyAlg.HUKS_ALG_AES
      },
      {
        tag: huks.HuksTag.HUKS_TAG_PURPOSE,
        value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT
      },
      {
        tag: huks.HuksTag.HUKS_TAG_KEY_SIZE,
        value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256
      },
      {
        tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE,
        value: huks.HuksCipherMode.HUKS_MODE_GCM
      },
      {
        tag: huks.HuksTag.HUKS_TAG_PADDING,
        value: huks.HuksKeyPadding.HUKS_PADDING_NONE
      },
      {
        tag: huks.HuksTag.HUKS_TAG_NONCE,
        value: nonce
      },
      {
        tag: huks.HuksTag.HUKS_TAG_ASSOCIATED_DATA,
        value: aad
      }
    ];

    const session = await huks.initSession(HUKS_KEY_ALIAS, { properties: initProperties });
    try {
      const finishOpts: huks.HuksOptions = {
        properties: initProperties,
        inData: plain
      };
      const result = await huks.finishSession(session.handle, finishOpts);
      const outData = result.outData;
      if (!outData || outData.length <= GCM_TAG_LEN) {
        throw new Error('HUKS encrypt returned empty output');
      }
      const nonceB64 = HuksVaultHelper.base64.encodeToStringSync(nonce);
      const cipherB64 = HuksVaultHelper.base64.encodeToStringSync(outData);
      return `${ENCRYPTED_PREFIX}${nonceB64}:${cipherB64}`;
    } catch (e) {
      try {
        await huks.abortSession(session.handle, { properties: [] });
      } catch (_) {}
      throw e as Error;
    }
  }

  static async decryptBytes(payload: string): Promise<Uint8Array | null> {
    if (!payload || !payload.startsWith(ENCRYPTED_PREFIX)) {
      return null;
    }
    const body = payload.substring(ENCRYPTED_PREFIX.length);
    const sep = body.indexOf(':');
    if (sep <= 0 || sep >= body.length - 1) {
      return null;
    }

    const nonce = HuksVaultHelper.base64.decodeSync(body.substring(0, sep));
    const combined = HuksVaultHelper.base64.decodeSync(body.substring(sep + 1));
    if (nonce.length !== GCM_NONCE_LEN || combined.length <= GCM_TAG_LEN) {
      return null;
    }

    const cipherText = combined.subarray(0, combined.length - GCM_TAG_LEN);
    const aeTag = combined.subarray(combined.length - GCM_TAG_LEN);
    const aad = HuksVaultHelper.encoder.encodeInto(GCM_AAD);

    await HuksVaultHelper.ensureMasterKey();
    const initProperties: Array<huks.HuksParam> = [
      {
        tag: huks.HuksTag.HUKS_TAG_ALGORITHM,
        value: huks.HuksKeyAlg.HUKS_ALG_AES
      },
      {
        tag: huks.HuksTag.HUKS_TAG_PURPOSE,
        value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT
      },
      {
        tag: huks.HuksTag.HUKS_TAG_KEY_SIZE,
        value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256
      },
      {
        tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE,
        value: huks.HuksCipherMode.HUKS_MODE_GCM
      },
      {
        tag: huks.HuksTag.HUKS_TAG_PADDING,
        value: huks.HuksKeyPadding.HUKS_PADDING_NONE
      },
      {
        tag: huks.HuksTag.HUKS_TAG_NONCE,
        value: nonce
      },
      {
        tag: huks.HuksTag.HUKS_TAG_ASSOCIATED_DATA,
        value: aad
      },
      {
        tag: huks.HuksTag.HUKS_TAG_AE_TAG,
        value: aeTag
      }
    ];

    const session = await huks.initSession(HUKS_KEY_ALIAS, { properties: initProperties });
    try {
      const result = await huks.finishSession(session.handle, {
        properties: initProperties,
        inData: cipherText
      });
      return result.outData ?? null;
    } catch (e) {
      try {
        await huks.abortSession(session.handle, { properties: [] });
      } catch (_) {}
      hilog.warn(DOMAIN, TAG, `decryptBytes failed: ${JSON.stringify(e)}`);
      return null;
    }
  }

  static async encryptString(plain: string): Promise<string> {
    if (!plain || plain.length === 0) {
      return '';
    }
    const bytes = HuksVaultHelper.encoder.encodeInto(plain);
    return await HuksVaultHelper.encryptBytes(bytes);
  }

  static async decryptString(payload: string): Promise<string> {
    const plainBytes = await HuksVaultHelper.decryptBytes(payload);
    if (!plainBytes || plainBytes.length === 0) {
      return '';
    }
    return HuksVaultHelper.decoder.decodeToString(plainBytes);
  }

  /// 获取或生成供 Flutter HiveAesCipher 使用的 32 字节数据加密密钥（经 HUKS 主密钥封装后持久化）。
  static async getOrCreateVaultKey(context: common.Context): Promise<string> {
    const prefs = await preferences.getPreferences(context, { name: VAULT_PREFS_NAME });
    const wrapped = (await prefs.get(WRAPPED_VAULT_KEY, '') as string) || '';
    if (wrapped.length > 0) {
      const raw = await HuksVaultHelper.decryptBytes(wrapped);
      if (raw && raw.length === 32) {
        return HuksVaultHelper.base64.encodeToStringSync(raw);
      }
    }

    const freshKey = await HuksVaultHelper.generateRandomBytes(32);
    const wrappedNew = await HuksVaultHelper.encryptBytes(freshKey);
    await prefs.put(WRAPPED_VAULT_KEY, wrappedNew);
    await prefs.flush();
    return HuksVaultHelper.base64.encodeToStringSync(freshKey);
  }
}
