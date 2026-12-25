/// <reference lib="dom" />
// Started by browser-check.sh: <server port> <DevTools port> <served folder> <seed>.
// Changes files at random and uses the listing page meanwhile. After each round the page's rows must equal the
// folder and the page's action must have worked. The first fault ends the run.
import * as fs from "node:fs"
import { type AddressInfo, connect, createServer, type Socket } from "node:net"

// A check that stops before its last line fails.
process.exitCode = 1

const [serverPort, devtoolsPort, root, seed] = process.argv.slice(2)
const PATIENCE_MS = 10_000
// The server lists a folder 100 ms after a change in it, so rows that came right can still go wrong.
const HOLD_MS = 150
const SLOW_LINE_MS = 75

let round = "the start"
const pageErrors: string[] = []

function fail(message: string): never {
  console.error(`FAIL at ${round}: ${message}`)
  for (const error of pageErrors) console.error(`  the page reported: ${error}`)
  console.error(`Repeat it with: scripts/browser-check.sh ${seed}`)
  process.exit(1)
}

async function until(done: () => unknown, message: () => string) {
  for (const end = Date.now() + PATIENCE_MS; !(await done()); await Bun.sleep(20)) {
    if (Date.now() > end) fail(message())
  }
}

async function part(what: string, rounds: number, run: () => Promise<void>) {
  const start = Date.now()
  for (let i = 1; i <= rounds; i++) {
    round = `"${what}", round ${i} of ${rounds}`
    await run()
    if (pageErrors.length) fail("the page has an error")
  }
  console.log(`ok: ${what}, ${rounds} rounds in ${((Date.now() - start) / 1000).toFixed(1)} s`)
}

// Mulberry32
let state = Number(seed)
function random(below: number) {
  state = (state + 0x6d2b79f5) | 0
  let t = Math.imul(state ^ (state >>> 15), 1 | state)
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t
  return ((t ^ (t >>> 14)) >>> 0) % below
}
const pick = <T>(from: T[]) => from[random(from.length)]

// ---- The browser, over the DevTools protocol

const targets = await (await fetch(`http://127.0.0.1:${devtoolsPort}/json/list`)).json()
const devtools = new WebSocket(targets.find((target: any) => target.type === "page").webSocketDebuggerUrl)
const answers = new Map<number, (message: any) => void>()
let dragData: any
devtools.onclose = () => fail("the browser closed the connection")
devtools.onmessage = ({ data }) => {
  const { id, method, params, ...answer } = JSON.parse(data)
  if (id) answers.get(id)?.(answer)
  else if (method === "Input.dragIntercepted") dragData = params.data
  else if (method === "Runtime.exceptionThrown")
    pageErrors.push(params.exceptionDetails.exception?.description ?? params.exceptionDetails.text)
  else if (method === "Runtime.consoleAPICalled" && params.type === "error")
    pageErrors.push(params.args.map((arg: any) => arg.description ?? arg.value).join(" "))
  else if (method === "Log.entryAdded" && params.entry.level === "error")
    pageErrors.push(`${params.entry.text} ${params.entry.url ?? ""}`)
}
await new Promise(resolve => (devtools.onopen = resolve))

let lastId = 0
const send = (method: string, params = {}) =>
  new Promise<any>(resolve => {
    answers.set(++lastId, resolve)
    devtools.send(JSON.stringify({ id: lastId, method, params }))
  })

// Runs the function in the page, so it sees only its arguments. Undefined while the page navigates.
async function page<Args extends unknown[], T>(run: (...args: Args) => T, ...args: Args): Promise<T | undefined> {
  const expression = `(${run})(...${JSON.stringify(args)})`
  const { result } = await send("Runtime.evaluate", { expression, returnByValue: true, userGesture: true })
  if (result?.exceptionDetails) fail(`${result.exceptionDetails.exception?.description} in ${run}`)
  return result?.result.value
}

async function press(key: string, windowsVirtualKeyCode: number) {
  await send("Input.dispatchKeyEvent", { type: "rawKeyDown", key, windowsVirtualKeyCode })
  await send("Input.dispatchKeyEvent", { type: "keyUp", key, windowsVirtualKeyCode })
}

// ---- The served folder and its listing

let dir = ""
let lineDelay = 0
const at = (name: string) => `${dir}/${name}`
const names = (folder = dir) => fs.readdirSync(folder).sort()
const isFolder = (name: string) => fs.statSync(at(name), { throwIfNoEntry: false })?.isDirectory() ?? false

function wantedRows(filter: string) {
  const shown = names().filter(name => name.includes(filter))
  const items = (count: number) => (count === 1 ? "1 item" : `${count} items`)
  return [
    ...shown.filter(isFolder).map(name => `${name}/ ${items(names(at(name)).length)}`),
    ...shown.filter(name => !isFolder(name)).map(name => `${name} ${fs.statSync(at(name)).size} B`),
  ].join(", ")
}

const pageRows = () =>
  page(() =>
    [...document.querySelectorAll<HTMLElement>("#entries > tr")]
      .map(row => {
        const folder = row.querySelector(".name a[data-phx-link=patch]")
        return `${row.dataset.name}${folder ? "/" : ""} ${row.querySelector(".size")!.textContent!.trim()}`
      })
      .join(", "),
  )

async function rowsAreRight(filter = "") {
  const want = wantedRows(filter)
  let got: string | undefined
  const wrong = () => `wrong rows\n  want: ${want}\n  got:  ${got}`
  await until(async () => (got = await pageRows()) === want, wrong)
  await Bun.sleep(HOLD_MS + lineDelay)
  got = await pageRows()
  if (got !== want) fail(wrong())
}

async function open(port: number | string, folder: string) {
  dir = `${root}/${folder}`
  const url = `http://127.0.0.1:${port}/${folder}`
  round = `the opening of ${url}`
  await send("Page.navigate", { url })
  await until(
    () =>
      page(url => {
        const main = (window as any).liveSocket?.main
        return location.href === url && main?.isConnected() && !document.querySelector(".phx-loading")
      }, url),
    () => `the page never went live: no live connection after ${PATIENCE_MS / 1000} s`,
  )
  await rowsAreRight()
}

const rowOf = (name: string) => `#entries > tr[data-name="${name}"]`

async function click(selector: string) {
  const found = await page(selector => {
    const element = document.querySelector<HTMLElement>(selector)
    element?.click()
    return !!element
  }, selector)
  if (!found) fail(`nothing to click at ${selector}`)
}

async function select(name: string) {
  await click(rowOf(name))
  await until(
    () =>
      page(
        (row, name) =>
          document.querySelector(row)?.getAttribute("aria-selected") === "true" &&
          document.querySelector<HTMLElement>("#inspector:not(.out)")?.dataset.name === name,
        rowOf(name),
        name,
      ),
    () => `a click on the row of ${name} did not select it`,
  )
}

// ---- Writing takes a login

await send("Runtime.enable")
await send("Log.enable")
await send("Emulation.setFocusEmulationEnabled", { enabled: true })
// The sidebar folds on a narrow page, and the page remembers that.
await send("Emulation.setDeviceMetricsOverride", { width: 1280, height: 900, deviceScaleFactor: 0, mobile: false })
await send("Input.setInterceptDrags", { enabled: true })
await send("Page.navigate", { url: `http://127.0.0.1:${serverPort}/.app/login` })
await until(
  () =>
    page(password => {
      const form = document.readyState !== "loading" && document.querySelector<HTMLFormElement>("#login-form")
      if (form) {
        form.querySelector<HTMLInputElement>("[type=password]")!.value = password
        form.requestSubmit()
      }
      return !!form
    }, process.env.WRITE_PASSWORD!),
  () => "no login form",
)
await until(() => page(() => location.pathname === "/"), () => "the login did not lead to the listing")

// ---- Random changes

const NAMES = Array.from({ length: 40 }, (_, i) => `n${String(i).padStart(2, "0")}`)

function changeOne(busy: string[]) {
  const name = pick(NAMES)
  if (busy.includes(name)) return
  const remove = (name: string) => fs.rmSync(at(name), { recursive: true, force: true })
  const exists = fs.existsSync(at(name))
  switch (random(8)) {
    case 0:
      remove(name)
      break
    case 1:
      remove(name)
      fs.mkdirSync(at(name))
      break
    case 2:
      remove(name)
      fs.writeFileSync(at(name), "x".repeat(random(900)))
      break
    case 3: {
      const to = pick(NAMES)
      if (!exists || to === name || busy.includes(to)) break
      remove(to)
      fs.renameSync(at(name), at(to))
      break
    }
    case 4:
      if (exists && !isFolder(name)) fs.appendFileSync(at(name), "yy")
      break
    case 5:
      if (!exists) fs.writeFileSync(at(name), "z")
      break
    default:
      if (isFolder(name)) fs.writeFileSync(`${at(name)}/i${random(9)}`, "x")
  }
}

function changeSome(busy: string[] = []) {
  for (let left = 1 + random(8); left > 0; left--) changeOne(busy)
  // So the next round has a row to act on.
  if (!names().length) fs.writeFileSync(at(NAMES[0]), "z")
}

console.log(`seed ${seed}`)
fs.mkdirSync(`${root}/random`)
dir = `${root}/random`
for (let i = 0; i < 25; i++) changeOne([])
await open(serverPort, "random")

await part("files change", 30, async () => {
  changeSome()
  await rowsAreRight()
})

await part("files change beside a selected row", 20, async () => {
  const selected = await page(() => !!document.querySelector("#entries > tr[aria-selected=true]"))
  if (!selected) await select(pick(names()))
  changeSome()
  await rowsAreRight()
})

await part("files change while the page renames one", 40, async () => {
  const from = pick(names())
  const to = pick(NAMES.filter(name => !names().includes(name)))
  const { ino } = fs.statSync(at(from))
  await select(from)
  await page(to => {
    const field = document.querySelector<HTMLInputElement>("#rename-name")!
    field.value = to
    field.form!.requestSubmit()
  }, to)
  changeSome([from, to])
  await until(
    () => !fs.existsSync(at(from)) && fs.statSync(at(to), { throwIfNoEntry: false })?.ino === ino,
    () => `the page did not rename ${from} to ${to}`,
  )
  await rowsAreRight()
})

const FILTER = "1"
round = "the filter"
await press("/", 191)
await send("Input.insertText", { text: FILTER })
await rowsAreRight(FILTER)
await part("files change under a filter", 20, async () => {
  changeSome()
  await rowsAreRight(FILTER)
})

// ---- Actions on a slow line

function slowLine() {
  const relay = (from: Socket, to: Socket) => {
    from.on("data", data => setTimeout(() => to.destroyed || to.write(data), SLOW_LINE_MS))
    from.on("close", () => setTimeout(() => to.destroy(), SLOW_LINE_MS))
    from.on("error", () => to.destroy())
  }
  const line = createServer(browser => {
    const server = connect(Number(serverPort), "127.0.0.1")
    relay(browser, server)
    relay(server, browser)
  })
  return new Promise<number>(resolve =>
    line.listen(0, "127.0.0.1", () => resolve((line.address() as AddressInfo).port)),
  )
}

fs.mkdirSync(`${root}/actions/box`, { recursive: true })
for (const name of "bdfhkmpt") fs.writeFileSync(`${root}/actions/${name}`, "x")
const slowPort = await slowLine()
lineDelay = SLOW_LINE_MS
await open(slowPort, "actions")

let added = 0
let previous = ""

// Changes files, then acts so soon after that the change reaches the page while the action waits for its answer:
// LiveView draws rows differently in an element that waits.
const action = (what: string, act: (name: string) => Promise<void>, prepare?: (name: string) => Promise<void>) =>
  part(what, 12, async () => {
    const files = names().filter(name => name !== "box")
    const name = pick(files.filter(name => name !== previous))
    previous = name
    await prepare?.(name)
    fs.writeFileSync(at(pick([..."acegjlnqsu"]) + added++), "x")
    if (files.length > 9 && random(3)) fs.rmSync(at(pick(files.filter(other => other !== name))))
    await Bun.sleep(60 + random(120))
    await act(name)
    await rowsAreRight()
  })

async function chooseInMenu(name: string, item: string) {
  const opened = await page(
    (row, item) => {
      ;(document.activeElement as HTMLElement | null)?.blur()
      document.querySelector<HTMLElement>(`${row} .rowbtn`)?.click()
      const button = document.querySelector<HTMLElement>(`${row} .menu:popover-open [data-act=${item}]`)
      button?.click()
      return !!button
    },
    rowOf(name),
    item,
  )
  if (!opened) fail(`the menu of ${name} did not open with ${item} in it`)
}

const landsInBox = (name: string) =>
  until(
    () => !fs.existsSync(at(name)) && fs.existsSync(at(`box/${name}`)),
    () => `${name} was not moved to box`,
  )

await action("menu Rename", async name => {
  await chooseInMenu(name, "rename")
  await until(
    () =>
      page(name => {
        const field = document.activeElement as HTMLInputElement | null
        return field?.id === "rename-name" && field.value === name
      }, name),
    () => `Rename did not put the cursor on the name ${name}`,
  )
})

await action("menu Move", async name => {
  await chooseInMenu(name, "move")
  await until(
    () =>
      page(name => {
        const form = document.querySelector<HTMLElement>("#move-dialog[open] #move-form")
        return form?.dataset.name === name
      }, name),
    () => `Move did not open its dialog for ${name}`,
  )
  await click('#picker .pick[phx-value-path="actions/box"]')
  await until(
    () =>
      page(() => {
        const button = document.querySelector<HTMLElement>("#move-form [type=submit]:not(:disabled)")
        button?.click()
        return !!button
      }),
    () => "the dialog did not take box as the destination",
  )
  await landsInBox(name)
})

await action("row click", select)

async function pointAt(selector: string) {
  const found = await page(selector => {
    const element = document.querySelector(selector)
    if (!element) return
    element.scrollIntoView({ block: "center" })
    const { x, y, width, height } = element.getBoundingClientRect()
    const middle = { x: x + width / 2, y: y + height / 2 }
    const hit = document.elementFromPoint(middle.x, middle.y)
    return element.contains(hit) && element.checkVisibility({ opacityProperty: true }) ? middle : undefined
  }, selector)
  return found ?? fail(`the user cannot point at ${selector}: it is missing, invisible or covered`)
}

const mouse = (type: string, x: number, y: number) =>
  send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 })

// Not on the name, which is a link: the browser lets the user drag any link.
async function pickUp(name: string) {
  dragData = undefined
  const { x, y } = await pointAt(`${rowOf(name)} .kind-col`)
  await mouse("mousePressed", x, y)
  await mouse("mouseMoved", x - 20, y)
  await until(() => dragData, () => `the drag of ${name} did not start`)
  const text = dragData.items.find((item: any) => item.mimeType === "text/plain")?.data
  if (text !== name) fail(`the drag of ${name} took ${text}`)
}

await action(
  "drag to a folder",
  async name => {
    const { x, y } = await pointAt('[data-drop="actions/box"]')
    for (const type of ["dragEnter", "dragOver", "drop"])
      await send("Input.dispatchDragEvent", { type, x, y, data: dragData })
    await mouse("mouseReleased", x, y)
    await landsInBox(name)
  },
  pickUp,
)

await action(
  "Delete key",
  async name => {
    await press("Delete", 46)
    await until(() => !fs.existsSync(at(name)), () => `the Delete key did not delete ${name}`)
  },
  select,
)

process.exit(0)
