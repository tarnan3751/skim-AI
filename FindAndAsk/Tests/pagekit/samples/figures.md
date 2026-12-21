Two boxes and an arrow, drawn with a stylesheet, an inline style and a marker:

```svg
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 160" width="800" height="320">
  <defs>
    <marker id="arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
      <path d="M0,0 L10,5 L0,10 z" fill="#333"/>
    </marker>
    <linearGradient id="g" x1="0" x2="0" y1="0" y2="1">
      <stop offset="0" stop-color="#dde8f6"/>
      <stop offset="1" stop-color="#ffffff"/>
    </linearGradient>
  </defs>
  <style>
    .box { fill: url(#g); stroke: #1f4e8c; stroke-width: 2 }
    .label { font-size: 15px; text-anchor: middle; fill: #111 }
  </style>
  <rect class="box" x="20" y="50" width="120" height="60" rx="6"/>
  <rect id="dashed" class="box" x="260" y="50" width="120" height="60" rx="6" style="stroke: #b00020; stroke-dasharray: 5 3"/>
  <line x1="140" y1="80" x2="255" y2="80" stroke="#333" stroke-width="2" marker-end="url(#arrow)"/>
  <text class="label" x="80" y="85">Input</text>
  <text class="label" x="320" y="85">Output</text>
  <text x="198" y="70" font-size="12" text-anchor="middle" fill="#555">f</text>
</svg>
```

A second figure that reuses the id `arrow`:

```svg
<svg viewBox="0 0 300 120" xmlns="http://www.w3.org/2000/svg">
  <defs><marker id="arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto"><path d="M0,0 L10,5 L0,10 z" fill="#1f4e8c"/></marker></defs>
  <circle cx="60" cy="60" r="40" fill="none" stroke="#1f4e8c" stroke-width="2"/>
  <line x1="100" y1="60" x2="200" y2="60" stroke="#1f4e8c" stroke-width="2" marker-end="url(#arrow)"/>
  <circle cx="240" cy="60" r="30" fill="#f2c14e"/>
</svg>
```

An svg written straight into the Markdown, with no viewBox:

<svg width="300" height="80" xmlns="http://www.w3.org/2000/svg">
  <rect x="5" y="5" width="290" height="70" fill="#eef5ee" stroke="#2e7d32"/>
  <text x="150" y="47" text-anchor="middle" font-size="16">plain html block</text>
</svg>

A fence that is not a drawing:

```svg
this is not svg at all
```

Done.
