import { tracked } from "@glimmer/tracking";
import { next } from "@ember/runloop";
import Service from "@ember/service";

export default class ChatChannelSummaryService extends Service {
  @tracked openChannelId = null;

  _mountedPanels = new Map();

  isOpenFor(channelId) {
    return Boolean(channelId) && this.openChannelId === channelId;
  }

  open(channelId) {
    this.openChannelId = channelId ?? null;
  }

  close(channelId = null) {
    if (channelId === null || this.openChannelId === channelId) {
      this.openChannelId = null;
    }
  }

  toggle(channelId) {
    if (this.isOpenFor(channelId)) {
      this.close(channelId);
    } else {
      this.open(channelId);
    }
  }

  registerPanel(channelId) {
    if (!channelId) {
      return;
    }
    this._mountedPanels.set(
      channelId,
      (this._mountedPanels.get(channelId) || 0) + 1
    );
  }

  unregisterPanel(channelId) {
    if (!channelId) {
      return;
    }
    const remaining = (this._mountedPanels.get(channelId) || 1) - 1;
    if (remaining > 0) {
      this._mountedPanels.set(channelId, remaining);
      return;
    }

    this._mountedPanels.delete(channelId);

    if (this.openChannelId === channelId) {
      next(() => {
        if (
          !this.isDestroyed &&
          !this._mountedPanels.has(channelId) &&
          this.openChannelId === channelId
        ) {
          this.openChannelId = null;
        }
      });
    }
  }
}
