A DFA that accepts the binary numbers divisible by 3. The state is the remainder so far; reading bit $b$ takes remainder $r$ to $(2r + b) \bmod 3$.

```dot
digraph DFA {
    rankdir=LR;
    node [shape=circle, style=filled, width=0.45, fixedsize=true];
    start [shape=point, width=0.08];
    q0 [shape=doublecircle, label="r0"];
    q1 [label="r1"];
    q2 [label="r2"];
    start -> q0;
    q0 -> q0 [label="0"];
    q0 -> q1 [label="1"];
    q1 -> q0 [label="1"];
    q1 -> q2 [label="0"];
    q2 -> q1 [label="0"];
    q2 -> q2 [label="1"];
}
```

Inserting 8, 3, 10, 1, 6, 14, 4, 7, 13 into an empty binary search tree gives:

```graphviz
digraph BST {
    node [shape=circle, width=0.36, fixedsize=true];
    8 -> 3; 8 -> 10;
    3 -> 1; 3 -> 6;
    6 -> 4; 6 -> 7;
    10 -> 14;
    14 -> 13;
}
```
