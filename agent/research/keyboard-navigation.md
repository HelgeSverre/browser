# Keyboard scrolling and sequential focus navigation

This milestone implements native input for an active document viewport. It does
not synthesize DOM keyboard or click events yet. That belongs with the event
model and document task work.

## Standards basis

- The [HTML focus model](https://html.spec.whatwg.org/multipage/interaction.html#focus)
  distinguishes focusable and sequentially focusable areas. A negative
  `tabindex` removes an element from sequential navigation. Positive values
  precede zero and omitted values. The document supplies the final ordered
  candidates.
- The [HTML sequential navigation algorithm](https://html.spec.whatwg.org/multipage/interaction.html#sequential-focus-navigation)
  associates Tab and Shift-Tab with forward and backward movement. When the
  document has no next candidate, focus returns to browser controls.
- The [HTML activation rules](https://html.spec.whatwg.org/multipage/interaction.html#activation-behavior-of-elements)
  require keyboard activation to have click-like default behavior. The present
  browser has no DOM event dispatch, so Return delegates only a focused link to
  its existing navigation path. Other controls remain candidates without an
  activation implementation.
- [CSSOM View](https://www.w3.org/TR/cssom-view-1/) defines the viewport and
  scrolling model. A focus move reveals offscreen target rectangles and clamps
  the resulting document scroll position.

## Native policy

`Viewport` receives page commands only when it is AppKit's first responder.
The address field retains its normal text editing behavior. Page Up and Down,
Home, End, Space, Shift-Space and vertical arrows scroll the document. Command-Up and Command-Down move to its edges. The [control delegate](https://developer.apple.com/documentation/appkit/nscontroltexteditingdelegate) handles Tab and Shift-Tab at the address field. The first or last eligible document target receives focus. Further traversal follows layout order and shows a focus ring. Return or keypad Enter follows a focused link once per key press.

Each focused target can have several rectangles because one inline link may
wrap across multiple lines. Layout returns their current viewport coordinates;
the viewport asks for another paint after changing scroll and retains identity
across reflow.
