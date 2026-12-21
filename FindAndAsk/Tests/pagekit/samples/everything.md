Dijkstra's algorithm finds the shortest distance from one source vertex $s$ to every other vertex of a graph whose edge weights are **non-negative**. It grows a set of finished vertices one at a time, always finishing the closest unfinished one next.[^greedy]

> [!DEFINITION] Shortest-path distance
> $\delta(s, v)$ is the smallest total weight of any path from $s$ to $v$, or $\infty$ when no path exists.

## The example graph

```dot
digraph G {
    rankdir=LR;
    node [shape=circle, width=0.42, fixedsize=true];
    s -> a [label="4"];  s -> b [label="1"];
    b -> a [label="2"];  a -> c [label="1"];
    b -> d [label="5"];  c -> d [label="3"];
    d -> t [label="2"];  c -> t [label="6"];
}
```

## The algorithm

```pseudocode
\begin{algorithm}
\caption{Dijkstra}
\begin{algorithmic}
\PROCEDURE{Dijkstra}{$G, w, s$}
    \FORALL{$v \in V$} \STATE $d[v] \gets \infty$ \ENDFOR
    \STATE $d[s] \gets 0$; $Q \gets V$ \COMMENT{a min-priority queue keyed by $d$}
    \WHILE{$Q \neq \emptyset$}
        \STATE $u \gets$ \CALL{ExtractMin}{$Q$}
        \FORALL{$(u, v) \in E$}
            \IF{$d[u] + w(u, v) < d[v]$}
                \STATE $d[v] \gets d[u] + w(u, v)$ \COMMENT{relax}
            \ENDIF
        \ENDFOR
    \ENDWHILE
\ENDPROCEDURE
\end{algorithmic}
\end{algorithm}
```

Each pass of the loop does the same three things:

```mermaid
flowchart TD
    A[Take the closest unfinished vertex u] --> B[Mark u finished]
    B --> C[Relax every edge leaving u]
    C --> D{Any vertex left?}
    D -->|yes| A
    D -->|no| E[All distances are final]
```

## Tracing it

| Step | Finished | $d[a]$ | $d[b]$ | $d[c]$ | $d[d]$ | $d[t]$ |
|---:|:---|:-:|:-:|:-:|:-:|:-:|
| 0 | — | 4 | **1** | $\infty$ | $\infty$ | $\infty$ |
| 1 | $s, b$ | **3** | 1 | $\infty$ | 6 | $\infty$ |
| 2 | $s, b, a$ | 3 | 1 | **4** | 6 | $\infty$ |
| 3 | $s, b, a, c$ | 3 | 1 | 4 | **6** | 10 |
| 4 | all | 3 | 1 | 4 | 6 | **8** |

> [!THEOREM] Correctness
> When $u$ is extracted from $Q$, $d[u] = \delta(s, u)$. The proof needs every $w(u, v) \ge 0$.

Why: take a shortest path to $u$ and let $(x, y)$ be its first edge that leaves the finished set $S$. Then $d[y] = \delta(s, y) \le \delta(s, u) \le d[u]$, so if $y \ne u$ the queue would have chosen $y$, not $u$.

```tikz
\begin{tikzpicture}[>=stealth, x=1.35cm, y=1.35cm]
  \draw[rounded corners=16pt, fill=gray!7, draw=gray!55] (-0.7,-1.05) rectangle (2.35,0.9);
  \node[gray!60!black, anchor=south west] at (-0.6,-1.0) {finished set $S$};
  \fill (0,0.2) circle (1.8pt) node[left] {$s$};
  \fill (1.95,-0.2) circle (1.8pt) node[below] {$x$};
  \fill (3.35,-0.2) circle (1.8pt) node[below] {$y$};
  \fill (4.7,0.55) circle (1.8pt) node[right] {$u$};
  \draw[dashed] (0,0.2) .. controls (0.9,-0.45) .. (1.95,-0.2);
  \draw[->, thick] (1.95,-0.2) -- node[above] {$w(x,y)$} (3.35,-0.2);
  \draw[dashed, ->] (3.35,-0.2) .. controls (4.1,-0.15) .. (4.7,0.55);
  \draw[dotted, thick, ->] (0,0.2) .. controls (1.2,1.7) and (3.9,1.6) .. node[above] {$d[u]$} (4.7,0.55);
\end{tikzpicture}
```

> [!WARNING]
> With a negative edge the greedy choice can be wrong: use Bellman–Ford instead, which runs in $O(VE)$.

## Cost

With a binary heap each `ExtractMin` and each decrease of a key costs $O(\log V)$, so the total is $O((V + E) \log V)$; with a plain array it is $O(V^2)$.[^fib] On a sparse graph ($E \approx 3V$) the heap wins quickly:

```vega-lite
{
  "data": {"sequence": {"start": 10, "stop": 1010, "step": 10, "as": "V"}},
  "transform": [
    {"calculate": "datum.V * datum.V", "as": "array, V²"},
    {"calculate": "4 * datum.V * log(datum.V) / log(2)", "as": "binary heap, (V+E) log V"},
    {"fold": ["array, V²", "binary heap, (V+E) log V"], "as": ["implementation", "operations"]}
  ],
  "mark": "line",
  "encoding": {
    "x": {"field": "V", "type": "quantitative", "title": "vertices V"},
    "y": {"field": "operations", "type": "quantitative", "title": "operations", "axis": {"format": "~s"}},
    "color": {"field": "implementation", "type": "nominal", "title": null}
  },
  "height": 190
}
```

## In Python

```python
import heapq

def dijkstra(graph, s):
    dist = {s: 0}
    heap = [(0, s)]
    while heap:
        d, u = heapq.heappop(heap)
        if d > dist[u]:
            continue                      # a stale entry
        for v, w in graph[u]:
            if d + w < dist.get(v, float("inf")):
                dist[v] = d + w
                heapq.heappush(heap, (d + w, v))
    return dist
```

> [!TIP] On the exam
> Write the table first: one row per extraction, and bold the vertex you finish.

[^greedy]: A greedy algorithm: it never revisits a decision.
[^fib]: A Fibonacci heap brings it down to $O(E + V \log V)$, mostly of theoretical interest.
