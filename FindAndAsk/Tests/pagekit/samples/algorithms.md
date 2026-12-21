Merge sort splits the array in half, sorts each half and merges the two sorted halves. It always takes $\Theta(n \log n)$ comparisons.

```pseudocode
\begin{algorithm}
\caption{Merge sort}
\begin{algorithmic}
\PROCEDURE{MergeSort}{$A, p, r$}
    \IF{$p < r$}
        \STATE $q \gets \lfloor (p + r) / 2 \rfloor$
        \STATE \CALL{MergeSort}{$A, p, q$}
        \STATE \CALL{MergeSort}{$A, q + 1, r$}
        \STATE \CALL{Merge}{$A, p, q, r$} \COMMENT{both halves are sorted now}
    \ENDIF
\ENDPROCEDURE
\end{algorithmic}
\end{algorithm}
```

The merge step walks both halves once:

```algorithm
\begin{algorithmic}
\FUNCTION{Merge}{$A, p, q, r$}
    \STATE $L \gets A[p..q]$, $R \gets A[q+1..r]$
    \STATE $i \gets 1$, $j \gets 1$
    \FOR{$k = p$ \TO $r$}
        \IF{$j > |R|$ \OR ($i \le |L|$ \AND $L[i] \le R[j]$)}
            \STATE $A[k] \gets L[i]$; $i \gets i + 1$
        \ELSE
            \STATE $A[k] \gets R[j]$; $j \gets j + 1$
        \ENDIF
    \ENDFOR
\ENDFUNCTION
\end{algorithmic}
```
