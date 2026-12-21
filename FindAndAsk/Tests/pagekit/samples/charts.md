How fast common running times grow, for inputs up to $n = 64$:

```vega-lite
{
  "data": {"sequence": {"start": 1, "stop": 64.5, "step": 0.5, "as": "n"}},
  "transform": [
    {"calculate": "datum.n", "as": "n"},
    {"calculate": "datum.n * log(datum.n) / log(2)", "as": "n log n"},
    {"calculate": "datum.n * datum.n / 16", "as": "n² / 16"},
    {"fold": ["n", "n log n", "n² / 16"], "as": ["growth", "steps"]}
  ],
  "mark": "line",
  "encoding": {
    "x": {"field": "n", "type": "quantitative", "title": "input size n"},
    "y": {"field": "steps", "type": "quantitative", "title": "steps"},
    "color": {"field": "growth", "type": "nominal", "title": null, "sort": ["n", "n log n", "n² / 16"]}
  }
}
```

Scores on the midterm, by question:

```vegalite
{
  "data": {"values": [
    {"question": "Q1", "average": 8.6}, {"question": "Q2", "average": 6.1},
    {"question": "Q3", "average": 7.4}, {"question": "Q4", "average": 4.9},
    {"question": "Q5", "average": 7.9}
  ]},
  "mark": {"type": "bar", "cornerRadiusEnd": 2},
  "encoding": {
    "x": {"field": "question", "type": "nominal", "axis": {"labelAngle": 0}, "title": null},
    "y": {"field": "average", "type": "quantitative", "scale": {"domain": [0, 10]}, "title": "average (out of 10)"}
  },
  "width": 300, "height": 160
}
```

$\sin x$ and its Taylor polynomial $x - x^3/6$ near zero:

```vega-lite
{
  "data": {"sequence": {"start": -3.2, "stop": 3.2, "step": 0.05, "as": "x"}},
  "transform": [
    {"calculate": "sin(datum.x)", "as": "sin x"},
    {"calculate": "datum.x - pow(datum.x, 3) / 6", "as": "x − x³/6"},
    {"fold": ["sin x", "x − x³/6"], "as": ["curve", "y"]}
  ],
  "mark": {"type": "line", "clip": true},
  "encoding": {
    "x": {"field": "x", "type": "quantitative"},
    "y": {"field": "y", "type": "quantitative", "scale": {"domain": [-2, 2]}},
    "color": {"field": "curve", "type": "nominal", "title": null},
    "strokeDash": {"field": "curve", "type": "nominal", "legend": null}
  },
  "height": 180
}
```
