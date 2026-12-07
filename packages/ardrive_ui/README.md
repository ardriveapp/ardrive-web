# ardrive_ui

The ArDrive design system: the components, tokens and type every screen in
ArDrive web is built from. Use these pieces instead of drawing your own, and
when one falls short, fix it here so every screen gets the fix.

This package is the web app's implementation of the
[ArDrive design system](https://ardrive.io/brand-kit/design-system.md), the
standard every ArDrive app follows, written in values rather than Flutter
(machine summary: [agents.json](https://ardrive.io/brand-kit/agents.json)).
A change to a token, the type scale, a component's look or a copy rule here
needs the same change there, in the
[public site](https://github.com/ardriveapp/public-site) repo at
`public/brand-kit/design-system.md`.

Some names end in `New` (`ArDriveButtonNew`, `ArDriveStandardModalNew`,
`ArDriveTypographyNew`, `ArDriveTextFieldNew`): they replaced older
components that have since been deleted, and kept the suffix.

## Tokens

| What | Use | Values |
|---|---|---|
| Colour | `ArDriveTheme.of(context).themeData.colorTokens` | Surfaces `containerL0`–`L3` and `containerRaised` (a card one step above its surroundings in both themes), text `textHigh`/`Mid`/`Low`, strokes, buttons, icons, and status colours |
| Status colour | `statusInfo…`, `statusWarning…`, `statusError…`, `statusSuccess…` | Each has `Fg` (icon, emphasis), `Container` (fill) and `Stroke` (edge). Body text on a status container stays `textHigh` |
| Spacing | `ArDriveSpacing` | `xxs` 4, `xs` 8, `sm` 12, `md` 16, `lg` 24, `xl` 32, `xxl` 48 |
| Radius | `ArDriveRadius` | `sm` 4 for small controls, `md` 8 for cards and notices, `lg` 12 for dialogs and sheets |
| Type | `ArDriveTypographyNew.of(context)` | Wavehaus. `heading1`–`6`, `paragraphXXLarge`–`paragraphSmall`, `caption`, each with a weight of `book`, `semiBold` or `bold`, or `light` for a figure (below). Phone sizes apply under 834 px |

Secondary buttons are a translucent tint (8% white in dark, 8% of a warm
near-black in light), so they read as a step up from whatever surface they sit
on.

The light theme's greys are warm. The surface greys (`solidGrey50`–`300`, so
every container, input and disabled fill), the table and menu backgrounds, and
the translucent fills and edges over them lean slightly toward the brand red,
the tint of the 2021 styleguide's Gallery `#F1EFF0`. Text and icon greys stay
neutral, so text never reads pink, and so do the scrims. White
(`containerRaised`) and the dark theme are unchanged. A new light grey follows
the same rule.

A figure that is the point of its block, such as the size on the permanence
panel, is set in `ArFontWeight.light` (Wavehaus 42 Light) at `heading3` size
or larger, with its label in a heavier weight beside or above it. The contrast
between the two carries the hierarchy. Light is for figures only: never for
running text, labels or anything under `heading3`, where it is too thin to
read.

The files declare their own weights, which CanvasKit reads in place of the
pubspec's: 42 Light is 400, 66 Book 500, 95 SemiBold 600 and 128 Bold 700.
Material's default weight is 400, so the Material theme lifts every default
style to Book: a plain `Text`, a tooltip or a field's label is Book, never
Light. (Material 2 snackbars take their default style from a theme of their
own, not this one, so a snackbar's text sets its own style.)
The 28 Thin and 158 ExtraBold cuts are not bundled; the app uses neither.
On the web, where CSS sets the numbers, ardrive.io declares Light as 300
and Book as 400 for the same reason.

Every colour comes from a token, in both themes. A literal colour, or a
Material one such as `Colors.green`, looks right in one theme only. The app's
`test/design_system_guard_test.dart` fails on a literal or Material colour,
or a Material spinner or progress bar, outside this package's style files; a
file with a real reason, such as a wallet's brand colour, is listed there
with that reason.

Only errors get a coloured box, from the brand reds (the `solidRed`
primitives). Info, warning and success notices are neutral: a raised surface,
its edge and the normal text colour, with the type's icon carrying the
meaning. Success keeps the brand Success green (`#18A957`, darker in light)
for its icon and small accents, such as a copy button's tick or a strong
password. Info and success tags are outlined, since their fill matches a
raised card. Don't add another coloured box: no blue, yellow, orange or pink,
and no green fill.

### Monospace

`ArDriveTypographyNew.of(context).code()` is Roboto Mono, Regular only. It
is for two kinds of text:

- Code, text-file previews and the note editor, where columns and markup
  have to line up.
- Transaction, file and drive IDs, wallet addresses and keys, whole or
  shortened (`abc123...xyz9`), where every character has to be told apart.
  An ArNS, ENS or SNS name is a name and stays in Wavehaus; the address
  under it is monospace.

Wavehaus stays the face for everything else, the same rule as the desktop
app (its D-046). The brand kit names no monospace face; ardrive.io uses the
system mono stack.

`code()` takes a `fontSize`, a step under the text beside it by default,
where monospace reads the same size. An ID or address that shares a row
with other things is drawn at its final width, so nothing moves when the
face loads and replaces the narrower fallback:

- `ArDriveIdText(id, style: typography.code())` for an ID on its own, and
  `ArDriveIdText.spansIn(sentence, id, idStyle: ...)` for one inside a
  sentence, such as "Owner: abc123...xyz9".
- `ArDriveLink` with a `code()` style sizes itself the same way.
- `ArDriveCopyField(isMonospace: true)` for a key or an ID to copy. A link
  stays in Wavehaus, key in it or not: it reads as an address to open.
- `ArDriveTextFieldNew(textStyle: typography.code())` for a field that takes
  an ID or a key. The field keeps the height of the others in the form.
- For anything else, `ArDriveMonospace.widthOf(text, fontSize)` gives the
  width.

The face is an asset, not an entry in the pubspec's fonts block: Flutter
web downloads every listed font before the first frame, and most sessions
never show code. `ArDriveMonospace` loads it the first time `code()` is
asked for, about 27 KB subset to Latin, and the text shows in Wavehaus until
it arrives. The licence is `assets/fonts/mono/OFL.txt`.

## Components

| Need | Component | Notes |
|---|---|---|
| A button | `ArDriveButtonNew` | `variant`: primary for the main action, secondary, or outline. `size`: see below. Sized to its label unless given `maxWidth`; `double.infinity` fills |
| A dialog | `ArDriveStandardModalNew` with `ModalAction`s | Opened with `showArDriveDialog` in the app. The last action is primary. Cancel and Close use `ModalAction.dismiss`, which is never red, even alone. The primary keeps the action's name (Upload stays Upload): settings only some people change fold into `ArDriveDisclosure` rows in the dialog, not a step behind Next. Set `scrollableContent` for long content |
| A dialog on a phone, or a menu from the bottom | `showArDriveBottomSheet` with `ArDriveBottomSheet` | Same title, spacing and action row as a dialog |
| A text link | `ArDriveLink`, or `ArDriveLink.span` inside text | Keyboard reachable and announced as a link. `external` adds the new-window icon; `isAction` announces an action such as Copy as a button |
| A message with a meaning | `ArDriveNotice` | `type`: info, warning, error or success. `layout`: inline box or full-width banner. Optional title, up to two actions (the main one last) and close button |
| A label beside an item's name | `ArDriveTag` | `type`: neutral (default), info or success, and an optional leading `icon`. Caption, semi-bold, on a quiet fill with `ArDriveRadius.sm`. There is no warning or error tag: those are status text |
| A status in a line of text | `ArDriveStatusText` | `type`: neutral, info, warning, error or success, each with its own icon. Error is red text and icon; warning is neutral text with the warning icon. Use it for "Lease ends in 12 days" or "2 drives could not be read", never a boxed tag |
| Nothing to show | `ArDriveEmptyState` | Icon, heading, a line of text, and up to two actions; `framed` adds a dashed frame for a place files can be dropped |
| Loading | `ArDriveSpinner` | `small` (16) in buttons and rows, `large` (32) on its own |
| Progress | `ArDriveLinearProgress` | A 4 px bar; leave `value` null when progress isn't known. `color` marks progress that has stalled or finished without moving the bar |
| A value to copy | `ArDriveCopyField` | Read-only field with a Copy link; `isSecret` masks it behind a reveal toggle |
| A text field | `ArDriveTextFieldNew` | |
| A form field that picks one of a list | `ArDriveSelectField` with `ArDriveChoice`s; in a reactive form, the app's `ReactiveArDriveSelectField` | A text field's look and height, label above. Opens the choices under it, at least as wide, the current one ticked |
| A button that picks one value from a menu | `ArDriveChoiceMenu` with `ArDriveChoice`s, its button an `ArDriveChoiceButton` | For a button that isn't a field: the rows-per-page picker, the crypto token, the storage unit, the note editor's headings |
| A menu of actions on a button or row | `ArDriveDropdown` with `ArDriveDropdownItem`s, each an `ArDriveDropdownItemTile` | Opens below its button, or above it in the lower half of the screen. `ArDriveDropdownItem.divider()` separates groups; it takes no tap and isn't announced. In the app, a drive's, folder's or file's menu comes from `lib/pages/drive_detail/components/item_menus.dart`, the same on every surface |
| A menu with menus inside it | `ArDriveSubmenu` with `ArDriveSubmenuItem`s | An item with `children` opens its menu beside it. The New menu |
| A menu of your own widgets, opened from code | `ArDriveMenuAnchor` with an `ArDriveMenuController` | `MenuAnchor`'s shape: `open()`, `close()`, `menuChildren`. The video players' speed menus |
| Anything else that floats over the page from a button | `ArDriveOverlay` | `anchor` places it; `closeOnBarrierTap` and `closeOnEscape` |
| An optional part of a dialog, folded to one row | `ArDriveDisclosure` | Icon, title, a summary of what is set and a chevron; opens to its content, lined up with the title. Rows stack with no gap between them, such as an upload's name and options. With `trailing` (a link) in place of content it does not fold |
| Pick one of a few | `ArDriveSegmentedControl` with `ArDriveSegment`s | 40 high; the chosen segment is filled. `expand` shares the width equally (a row of amounts); otherwise it hugs its labels (a two-way switch). `wrap` puts a segment in a menu that opens from it |
| Content on a surface that is dark in both themes, such as a video | `ArDriveOnDark` | Its child takes the dark theme's tokens, so text, spinners and buttons need no literal colours |

### A dialog's work stays in it

A dialog does its work in place, never with another dialog on top:

- While it runs, the primary is busy (`ModalAction(isLoading: true)`) and
  Cancel is held (`ModalAction.close(isEnable: false)`), which holds the
  close button too. The rest of the dialog stays as it was, and takes no
  input, the keyboard's included.
- Holding the buttons does not stop the dialog being dismissed some other
  way: show a dialog that does work with `barrierDismissible: false`, so a
  click outside it can't close it mid-way, and wrap its content in
  `PopScope(canPop: !busy)`, so the system Back gesture can't either.
- When it fails, the dialog says so in an `ArDriveNotice` (error) above its
  actions, with a way to fix or retry, and stays open.
- When it succeeds, the dialog closes, or shows its result in place.

The app's `test/design_system_guard_test.dart` fails on any call to
`showProgressDialog(`, which opens a wait as a second dialog, outside the
files it lists while they move their waits into their own dialogs. A dialog
that swaps its own content for a `ProgressDialog` is the pattern above and
passes.

### Menus

Every menu looks the same: the dropdown card, with `ArDriveRadius.md` corners,
the standard shadow and the dropdown surface. Build new menus from the
components above, not Material's `MenuAnchor`, `PopupMenuButton` or
`DropdownButton`, or flutter_portal's `PortalTarget`: their items sit under
the page in the browser's accessibility tree, so with it on a click lands on
the row behind the menu.

A menu that picks a value uses `ArDriveChoiceItem` rows, which
`ArDriveChoiceMenu` and `ArDriveSelectField` build for you: 40 high, a 16 px
slot before the label that holds a tick on the current value, the label in
`textHigh`, the menu's hover colour on hover or keyboard focus. Opened from
the keyboard the menu focuses the current value; Up and Down move, Enter
picks, Escape or Tab closes, and focus goes back to the button.

`test/design_system_guard_test.dart` fails on a Material or reactive_forms
menu or dropdown anywhere in the app.

The menus open in the navigator's overlay, so their content is built there,
not under the button:

- It can read what is provided above the navigator, which is everything the
  app provides in `main.dart` and around the navigator in the router, but not
  a page's own providers. Read those in the page and pass values or callbacks
  in.
- It takes the button's text style and themes with it, over a transparent
  `Material`.
- It shows and hides on the frame after it is asked to. A widget test that
  checks on the exact frame pumps once more.
- While a dialog covers its page it goes offstage, and it comes back as it was
  when the dialog closes.

### Button sizes

There are three, and a button's place decides its size, so every button in the
same place is the same height.

| Size | Height | Where |
|---|---|---|
| `compact` | 36 | Inside a card, banner, list row or notice |
| `regular` (default) | 40 | Dialog actions, toolbars, and anywhere else |
| `large` | 48 | A full-width button that is a page's main action, such as sign-in or an empty page |

## Tests

```sh
cd packages/ardrive_ui
flutter test
```

Tests wrap a widget in `ArDriveApp(builder: (context) => MaterialApp(...))`,
which provides the dark theme; pass `themeData: lightTheme()` for light.
`test/src/styles/status_colors_test.dart` checks that every status colour pair
meets WCAG AA contrast for text (4.5:1) in both themes, that info, warning
and the success box are grey and that error is one of the brand reds, so a status colour that breaks
any of those fails the suite.
