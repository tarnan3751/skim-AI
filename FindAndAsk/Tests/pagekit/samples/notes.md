> [!DEFINITION] Eigenvector
> A nonzero vector $\mathbf{v}$ is an eigenvector of $A$ when $A\mathbf{v} = \lambda \mathbf{v}$ for some scalar $\lambda$, its eigenvalue.

> [!THEOREM] Spectral theorem
> Every real symmetric matrix is diagonalizable by an orthogonal matrix: $A = Q \Lambda Q^{\mathsf T}$.

The eigenvalues are the roots of the characteristic polynomial $\det(A - \lambda I)$.[^char] For a $2 \times 2$ matrix that is $\lambda^2 - (\operatorname{tr} A)\lambda + \det A$.[^trace]

> [!EXAMPLE]
> For $A = \begin{pmatrix} 2 & 1 \\ 1 & 2 \end{pmatrix}$: $\lambda^2 - 4\lambda + 3 = 0$, so $\lambda = 1$ and $\lambda = 3$.

> [!TIP]
> Check your eigenvalues: they add up to the trace and multiply to the determinant.

> [!NOTE]
> A matrix can have complex eigenvalues even when all its entries are real.

> [!IMPORTANT]
> Eigenvectors for distinct eigenvalues are linearly independent.

> [!WARNING]
> $\det(A - \lambda I) = 0$, not $\det(A) - \lambda = 0$.

> [!CAUTION]
> Row reduction changes the eigenvalues; do not row-reduce $A$ first.

> [!UNKNOWN]
> An unknown kind stays a plain quotation.

[^char]: Some books use $\det(\lambda I - A)$; the roots are the same.
[^trace]: The trace is the sum of the diagonal entries.
[^unused]: A note that nothing refers to is not listed.
