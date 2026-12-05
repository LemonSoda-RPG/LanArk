import { window } from '@kit.ArkUI';

/**
 * AppStorage key the root page reads to know it must cover itself.
 *
 * Also written as a literal in `Index`'s `@StorageProp`, because a decorator
 * argument has to be a literal, so the two names must stay in step.
 */
export const PRIVACY_COVER_KEY: string = 'lanarkPrivacyCover';

/**
 * Whether the application should be covered, for one window-stage event.
 *
 * Only `PAUSED` and `HIDDEN` turn the cover on: `INACTIVE` also fires when the
 * user merely pulls down the notification/control shade or opens a transient
 * system overlay, which caused the whole screen to flash blurred. `PAUSED`
 * arrives in time before the task switcher captures its snapshot when leaving
 * the app, and `ACTIVE` / `RESUMED` clear the cover when returning.
 *
 * Returns `undefined` for the events that say nothing about the cover, so the
 * caller leaves it as it is.
 */
export function privacyCoverForStageEvent(
  event: window.WindowStageEventType): boolean | undefined {
  if (event === window.WindowStageEventType.PAUSED ||
    event === window.WindowStageEventType.HIDDEN) {
    return true;
  }
  if (event === window.WindowStageEventType.ACTIVE ||
    event === window.WindowStageEventType.RESUMED) {
    return false;
  }
  return undefined;
}
