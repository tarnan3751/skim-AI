A TCP connection is opened with a three-way handshake. Each side picks an initial sequence number and the other acknowledges it, so both directions agree on where the byte stream starts.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: SYN, seq = x
    S->>C: SYN-ACK, seq = y, ack = x + 1
    C->>S: ACK, ack = y + 1
    Note over C,S: Connection established
    C->>S: Data
```

The same exchange seen as states of the client:

```mermaid
stateDiagram-v2
    [*] --> CLOSED
    CLOSED --> SYN_SENT: send SYN
    SYN_SENT --> ESTABLISHED: receive SYN-ACK / send ACK
    ESTABLISHED --> FIN_WAIT: close
    FIN_WAIT --> CLOSED: receive ACK
```

How to decide whether a lost segment needs a retransmission:

```mermaid
flowchart LR
    A[Segment sent] --> B{ACK before timeout?}
    B -->|yes| C[Advance the window]
    B -->|no| D[Retransmit]
    D --> E[Double the timeout]
    E --> B
```
