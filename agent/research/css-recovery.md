# CSS stylesheet recovery for Acid2

## Scope

Acid2 exercises CSS Syntax recovery without depending on a special test path.
The implementation keeps valid declarations before and after malformed input,
while invalid declarations produce no cascade candidate.

## Relevant source material

- [CSS Syntax Level 3, consume a declaration](https://www.w3.org/TR/css-syntax-3/#consume-a-declaration)
- [CSS Syntax Level 3, consume a simple block](https://www.w3.org/TR/css-syntax-3/#consume-simple-block)
- [CSS 2.1, declaration error handling](https://www.w3.org/TR/CSS21/syndata.html#parsing-errors)
- [Acid2 original test](https://www.webstandards.org/files/acid2/test.html)

## Implemented rules

- Backslash escapes suppress delimiter behavior for the escaped code point.
- Quotes and functional blocks prevent semicolons and braces from being parsed
  as declaration or rule boundaries.
- Unterminated comments stop parsing safely.
- An unknown property or malformed priority annotation discards its declaration.
- A nonzero unitless value is rejected for width-like properties.
- A background with more than one color token is invalid.
- Rules nested beyond a fixed parser depth are discarded.

## Intentional limits

The current parser preserves CSS values as text. It does not fully tokenize all
CSS value grammars or implement every named CSS color. The recovery paths cover
the Acid2 syntax forms and avoid treating malformed declarations as valid
computed style.
