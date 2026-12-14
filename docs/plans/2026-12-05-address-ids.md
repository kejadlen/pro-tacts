# Address ids

2026-12-05. Every address row gets an id of its own, and a write
keeps that id for the address it names. This changes migration 018
before it lands, so no deployed database holds the earlier shape.

## Why

The book is getting a Christmas-card list. Each entry has its own
name, the one the envelope uses, and points at an address in the
book. For the entry to follow a move, the address it points at needs
an identity that lasts from one write to the next.

As 018 first stood, `addresses` was keyed by entity and position, and
every write deleted the entity's rows and inserted them again. A
client that reordered a contact's addresses, or deleted the first one,
would have moved every link onto a different address without saying
so.

## What was set aside

Addresses could have become entities, each one shared by every contact
and group that lives there. That would also let an address carry
components of its own. It was set aside because nothing needs sharing:
a household already shares one address through the group that lends
it. Entity-hood would not have
solved the hard part, which is the same in either shape: a vCard's
`ADR` carries no id, so the server has to work out which stored
address an incoming line is.

## The id

The id is an integer under SQLite's `AUTOINCREMENT`, so a deleted
address's id is never handed to another address. It does not leave the
server in any card. `position` stays as a column unique within its
entity, and still sets the order.

## Matching a write

A write hands the store an entity's whole new address list. The store
pairs that list with the stored rows in two passes, like the ones
`EditedContact` runs for lent addresses
(`docs/plans/2026-10-25-contacts-on-entities.md`, "Matching what comes
back"):

1. An address that says what a stored row says, meaning the same
   seven components and the same label, takes that row.
2. If exactly one address and exactly one row are left over, the
   address is an edit of that row and takes it.

Any other leftover row is deleted, and any other leftover address
gets a new row. Pairing two edits at once would be a guess, so a
Christmas-list entry whose address is deleted this way has to be
fixed by hand rather than silently pointing at the wrong address.

A member's edit to a lent address skips the matching. The edit names
the group's row by its id, so the row keeps it however much else the
PUT moved, and an edit naming a row deleted since does nothing.

## The dump

The dump writes each address with its id first (`tasks/db.rake`), a
card's and a group's alike, so a link restored from a dump names the
address it named before. `Address` itself carries no id: two addresses
that say the same thing stay equal whichever rows hold them, so the
store hands the id out beside the address
(`ContactDetails::StoredAddress`).
