# Summary sheet

Some **bold**, some *italic*, some ~~struck~~ text, `inline code`, and a [link](https://example.com/should-not-load) whose target is dropped.
An image is not loaded: ![a cat photo](https://example.com/cat.png).

## Lists

1. First
2. Second
   - nested bullet
   - another with `code`
3. Third

4. Fourth, after a gap

- [x] done task
- [ ] open task

## Table

| Method | Time | Space | Stable |
|:-------|-----:|:-----:|:------:|
| Merge sort | $O(n \log n)$ | $O(n)$ | yes |
| Quicksort | $O(n \log n)$ avg | $O(\log n)$ | no |
| Heap sort | $O(n \log n)$ | $O(1)$ | no |

## Code

```python
def mean(xs):
    """Average of a list; $ and _ are fine in code."""
    return sum(xs) / len(xs)  # a_b_c
```

> A blockquote with a formula $e^{i\pi} + 1 = 0$ and a second sentence
> that wraps onto the next line of the quote.

---

Term
: is not a definition list in GFM, so this stays a paragraph.

Final paragraph with a very long unbreakable token: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.
