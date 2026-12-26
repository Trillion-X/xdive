# tools/read-the-newest-seeds-about-a-subject

First slice of V27 (voice plan, read before act). An AI that states what was decided or what state something is in reads the newest rows about that subject from the shared seeds first, and its answer names the seed ids it read.

- `read-data/seed_citations.py`: the pure rules. A subject's rows are those whose `words` or `his_words` contain the subject, newest first. A state answer `{"subject", "read_seed_ids", "statement"}` passes only when every id is a row of that subject, in newest-first order, starting with the newest row. Which word counts is for the reader to judge: the newest one wins.
- `do-work/read-seeds.py`: `read SUBJECT` prints the subject's rows and their ids; `check ANSWER.json` re-reads the rows and exits 1 with reasons when the answer fails. Rows come from `tool:run-sql-in-my-database` through the engine operation `tools:run`, with the database password held by the vault.
- `do-work/recall.py query "SUBJECT"`: what was said, decided and written about a subject. **The last seven days come first, complete and newest on top**, then the decisions, then older things, marked as older. A thing without a date of its own says so.
- `do-work/last_seven_days.py`: the first part of that answer. It searches small pieces of each message by meaning and by word beginnings. Pieces and vectors stay in `~/.local/state/recall-last-seven-days/` on this computer, are made by the local model only and are forgotten after seven days. What isn't ready yet is said in the first line.
- `test/test_seed_citations.py`: fixture tests only. The fixtures are planted in the test file and are never written to `public.seeds`.

Run: `python3 -I test/test_seed_citations.py`; `python3 -I do-work/read-seeds.py read hooks`; `python3 -I do-work/read-seeds.py check answer.json`.

Not yet: a grade rule row (the check command is the grade mechanism until the rules owner's table is found).
