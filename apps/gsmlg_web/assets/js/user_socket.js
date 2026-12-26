import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import { ThemeSwitcher, PageHeader, Spotlight, DuskmoonPopover } from "duskmoon_phoenix/hooks";

const hooks = { ThemeSwitcher, PageHeader, Spotlight, DuskmoonPopover };

let token;

export const startSocket = (t) => {
  if (t) token = t;
  const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content");
  const params = { _csrf_token: csrfToken };
  if (token != null) {
    params.token = token;
  }
  // LiveSocket for LiveView — connects to /live
  const liveSocket = new LiveSocket("/live", Socket, { params, hooks, longPollFallbackMs: 2500 });
  return liveSocket;
};

export const joinChannels = () => {
  // Separate raw Socket for custom channels — connects to /socket (UserSocket)
  const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content");
  const userSocket = new Socket("/socket", { params: { _csrf_token: csrfToken } });
  userSocket.connect();

  const channel = userSocket.channel("node:lobby", {});
  channel.join()
    .receive("ok", resp => { console.log("Joined successfully", resp) })
    .receive("error", resp => { console.log("Unable to join", resp) });

  channel.on('node_info', (info) => {
    console.log('node info: ', info);
  });
  channel.on('list_info', (info) => {
    console.log('list info: ', info);
  });
};
