# Eggshell native sharing

The sharing companion copies Eggshell's native indexed databases between
explicitly configured authorities. It does not serialize a complete graph,
materialize a JSON `.egg` file, or place network work in an agent hook.

Each chat publishes a small head notice after its local database commit. A
sync copies the immutable objects reachable from that head and publishes the
receiver's head only after those objects are durable. Later syncs stop at
objects the receiver already owns, so unchanged Merkle subtrees are reused.
Older delivery cannot roll a database back, and different roots at the same
database generation are rejected.

The current transport is an explicitly provisioned directory. Run it as a
separate service or scheduled process. Authentication, encryption in transit,
and organization authorization must be provided by the storage deployment;
the directory transport is not the future hosted service protocol.

## Build and test

```sh
cd sharing/native
LEAN_NUM_THREADS=1 lake build eggshell_share native_tests
test_root="$(mktemp -d /private/tmp/eggshell-native-sharing.XXXXXX)"
.lake/build/bin/native_tests "$test_root"
```

The focused test creates two independent authorities and verifies initial
publication, receipt, an incremental correction, idempotent replay, preserved
database identity, and the absence of a legacy graph file.

## Configure

Start with existing absolute directories for the exchange and each local
authority:

```sh
eggshell_share create-exchange /srv/eggshell/exchange

eggshell_share init /work/project/.eggs/share team alice \
  /work/project/.eggs/work.egg \
  /srv/eggshell/exchange \
  alice,bob

eggshell_share sync /work/project/.eggs/share
eggshell_share status /work/project/.eggs/share
eggshell_share config /work/project/.eggs/share
eggshell_share add-member /work/project/.eggs/share carol
eggshell_share remove-member /work/project/.eggs/share carol
```

`config` prints an Eggshell profile that keeps the local authority writable
and opens each received authority read-only. Review it before installing it.

## Storage and failure behavior

- Source, exchange, and received views all use the same native indexed DB.
- Every chat has an independent writer; synchronization processes chats and
  peers sequentially and streams directory entries.
- There is no fixed client-count or retained-database-size limit in the
  sharing format. Membership is stored one authorization entry at a time and
  synchronization streams it. Returned error samples are capped so a broad
  outage cannot exhaust process memory.
- A crash while copying leaves the previous destination head published.
  Repeating sync reuses already durable immutable objects and resumes the
  remaining frontier.
- A head notice is at most 4 KiB and contains authority, chat, database,
  generation, and immutable root identities. Remote text is never used as a
  filesystem path.

The currently verified path is a local directory transport. Hosted membership,
end-to-end authenticated transport, damaged-cache replacement, event-driven
change discovery, and large-fleet performance evidence remain separate work;
Amazon-scale operation is not yet established by this test.
