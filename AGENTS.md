SlimServe on Phoenix 1.8: a server-rendered web app, no database.

## Stack

- Erlang 29.1.3 and Elixir 1.20.5, pinned in `.tool-versions` (`mise install`).
- Phoenix 1.8 with LiveView, Bandit, Tailwind v4 and esbuild. No Ecto, no mailer, no gettext.
- Rust 1.91 or newer with cargo, installed on the host: `mix compile` builds `native/slimserve_notify`,
  a NIF around the `notify` crate for `SlimServe.Watcher`, into `priv/native/`. Copy `_build` together
  with `priv/native`, because Mix does not see that the library is missing.
- Gates, in two Mix aliases. `mix precommit` runs in seconds: compile with warnings as errors,
  a check that every test `Scenario:` title names a spec scenario, `deps.unlock --check-unused`,
  Styler (through `mix format`), Credo and the tests. `mix ci` runs those plus `hex.audit`,
  Sobelow at medium confidence, mix_audit, Dialyzer, the coverage floor and the strict OpenSpec
  validate of `openspec/specs/`, on bun. CI runs `mix ci`.
- Specs in `openspec/specs/` are the behaviour list. A behaviour change edits its spec in the same
  commit, and a test that covers a scenario has a name that is `Scenario: <exact title>`.

## Project rules

- Run `mix precommit` before every commit and fix what it reports. A red gate, there or in
  `mix ci`, is never skipped or silenced.
- UI follows the graphite-ui skill: its tokens and component CSS live in `assets/css/app.css`.
  Load the skill before building or restyling any screen. There is no daisyUI.
- The browser pipeline sends `content-security-policy: default-src 'self'; img-src 'self' data:; base-uri 'self'; frame-ancestors 'self'; form-action 'self'`.
  So no inline `<script>` or `<style>`, and no `style=` attributes: put CSS in `app.css` and JS in
  `assets/js/` or a colocated hook.

### Phoenix v1.8 guidelines

- **Always** begin your LiveView templates with `<Layouts.app flash={@flash} ...>` which wraps all inner content
- Phoenix v1.8 moved the `<.flash_group>` component to the `Layouts` module. You are **forbidden** from calling `<.flash_group>` outside of the `layouts.ex` module
- Out of the box, `core_components.ex` imports an `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for hero icons. **Always** use the `<.icon>` component for icons, **never** use `Heroicons` modules or similar
- **Always** use the imported `<.input>` component for form inputs from `core_components.ex` when available. `<.input>` is imported and using it will save steps and prevent errors
- If you override the default input classes (`<.input class="myclass px-2 py-1 rounded-lg">)`) class with your own values, no default classes are inherited, so your
custom classes must fully style the input

### JS and CSS guidelines

- Tailwind v4 needs no `tailwind.config.js`; keep the `@import "tailwindcss" source(none)` and `@source`
  lines at the top of `app.css`
- **Never** use `@apply` when writing raw css
- Out of the box **only the app.js and app.css bundles are supported**
  - You cannot reference an external vendor'd script `src` or link `href` in the layouts
  - You must import the vendor deps into app.js and app.css to use them
  - **Never write inline <script>custom js</script> tags within templates**


## Traps no gate catches

- A stream needs `phx-update="stream"` and an id on its parent. Streams cannot be filtered or
  counted: re-stream with `reset: true` to filter, and keep a separate assign for a count.
- A hook that manages its own DOM needs `phx-update="ignore"`.
- Loop in templates with `:for={...}` or `<%= for %>`, never `Enum.each`.
- HEEx comments are `<%!-- --%>`. A `<!-- -->` comment ships to the browser.
- Return or rebind the socket from `push_event/3`, or the event is never sent.
- Tests start processes with `start_supervised!`. They do not call `Process.sleep`: monitor the
  process and assert on its DOWN message, or call `:sys.get_state` to sync.
- Tests assert on element ids with `has_element?`, not on raw HTML. LiveViewTest runs no
  JavaScript, so it does not test a hook's behaviour.
- No `String.to_atom` on user input.
