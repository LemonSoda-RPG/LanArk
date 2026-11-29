import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';

const PREFERENCES_NAME: string = 'lanark_library_progress';
const OVERLAY_KEY: string = 'progress_overlay';
const READ_KEY: string = 'read_overlay';

/**
 * Page positions and read times changed since the library index was written.
 *
 * The index file embeds every archive together with its tags, so persisting a
 * single page turn used to re-serialise the whole library on the UI thread.
 * Only the archives touched since the last full refresh are kept here as two
 * small maps (page position, last read time) and merged back in when the index
 * is loaded.
 *
 * The server records both values as well, so these maps only cover the window
 * between a page turn and the next full refresh; they exist so the history order
 * survives a restart even when the server does not track reading progress.
 */
export class LibraryProgressOverlayRepository {
  private readonly context: common.UIAbilityContext;
  private readonly namespaceSuffix: string;

  constructor(context: common.UIAbilityContext, serverUrl: string = '') {
    this.context = context;
    this.namespaceSuffix = serverUrl.length > 0 ? `_${this.hash(serverUrl)}` : '';
  }

  private overlayKey(): string {
    return `${OVERLAY_KEY}${this.namespaceSuffix}`;
  }

  private readKey(): string {
    return `${READ_KEY}${this.namespaceSuffix}`;
  }

  private hash(value: string): string {
    let hash: number = 5381;
    for (let index: number = 0; index < value.length; index += 1) {
      hash = ((hash * 33) ^ value.charCodeAt(index)) >>> 0;
    }
    return hash.toString(16);
  }

  async load(): Promise<Record<string, number>> {
    return this.loadNumberMap(this.overlayKey());
  }

  /** Epoch seconds of the last local read, per archive id. */
  async loadReadTimes(): Promise<Record<string, number>> {
    return this.loadNumberMap(this.readKey());
  }

  private async loadNumberMap(key: string): Promise<Record<string, number>> {
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(this.context, PREFERENCES_NAME);
      const raw: preferences.ValueType = await store.get(key, '');
      if (typeof raw !== 'string' || raw.length === 0) {
        return {};
      }
      return JSON.parse(raw) as Record<string, number>;
    } catch (error) {
      // A missing or unreadable overlay simply means nothing has changed yet.
      return {};
    }
  }

  async save(overlay: Record<string, number>, readTimes: Record<string, number>): Promise<void> {
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(this.context, PREFERENCES_NAME);
      // Both maps describe the same page turn, so they share one flush.
      await store.put(this.overlayKey(), JSON.stringify(overlay));
      await store.put(this.readKey(), JSON.stringify(readTimes));
      await store.flush();
    } catch (error) {
      // Local progress is best-effort and must never interrupt reading.
    }
  }

  async clear(): Promise<void> {
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(this.context, PREFERENCES_NAME);
      await store.delete(this.overlayKey());
      await store.delete(this.readKey());
      await store.flush();
    } catch (error) {
      // Best-effort: a stale overlay is merged again on the next full refresh.
    }
  }
}
