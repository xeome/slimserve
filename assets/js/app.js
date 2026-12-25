import "phoenix_html"
import {Serializer, Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/slimserve"
import topbar from "../vendor/topbar"

// SlimServeWeb.LiveSerializer sends a large message as gzip in a binary frame. Unpacking is async,
// so every message waits for the one before it.
let last = Promise.resolve()
const decode = (data, callback) => {
  last = last.then(async () => {
    if(typeof data !== "string"){
      data = await new Response(new Blob([data]).stream().pipeThrough(new DecompressionStream("gzip"))).text()
    }
    Serializer.decode(data, callback)
  }).catch(error => console.error(error))
}

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/.app/live", Socket, {
  longPollFallbackMs: 2500,
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks},
  // 2.0.0 is Phoenix's own version, all in plain text.
  vsn: window.DecompressionStream ? "2.0.1" : "2.0.0",
  decode,
})

topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

liveSocket.connect()

window.liveSocket = liveSocket

if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

