The same loop, summing an array of 32-bit integers, at three levels.

```c
int sum(const int *a, size_t n) {
    int total = 0;              /* accumulator */
    for (size_t i = 0; i < n; i++)
        total += a[i];
    return total;
}
```

```x86asm
; ESI = address of the array, ECX = count; result in EAX
sum:    xor   eax, eax          ; total = 0
        jecxz done
next:   add   eax, [esi]        ; total += *a
        add   esi, 4            ; next element
        loop  next
done:   ret
```

```python
def total(values: list[int]) -> int:
    """Pythonic, and as fast as the loop."""
    return sum(values)
```

Plain output stays plain:

```text
$ ./sum 1 2 3
6
```
