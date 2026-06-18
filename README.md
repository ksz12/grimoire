# memory-architecture

A decision-ready design doc brainstorming and comparing architectures for giving
Claude durable, structured memory — grounded in the existing file-based memory
system and tmux "fleet" harness on this machine. It frames the capture →
consolidate → recall → forget jobs, diagnoses the current system's failure
modes, analyzes six candidate substrates (flat markdown, SQLite, vector store,
knowledge graph, MCP server, hybrid) against the same criteria and a trade-off
matrix, works through cross-cutting dimensions and a three-scope model
(global / project / fleet-shared), and lands on one recommendation with a
migration sketch. Design only — no code, no prototype. See [DESIGN.md](DESIGN.md).
