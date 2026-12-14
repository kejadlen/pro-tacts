require_relative "../test_helper"

require "hegel"

require "pro_tacts/birthday"
require "pro_tacts/stored_contact"
require "pro_tacts/edited_contact"
require "pro_tacts/store"
require "pro_tacts/vcard"

# The edit on its own, with no store behind it: what Store#put writes
# is decided here from the submission and the contact before it, so
# each branch can be read off its inputs. test_store.rb holds the same
# rules through a write, where the rows and the served card are what
# is checked.
class EditedContactTest < Minitest::Test
  include Sentry::TestHelper
  include SentryMessages
  include Hegel::Syntax::Methods

  AIDEN = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:aiden\r\nEND:VCARD\r\n"
  APRIL_12 = ProTacts::Birthday.new(year: 1985, month: 4, day: 12)
  HOUSEHOLD_ADDRESS = "ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom" #: String
  EDITED_ADDRESS = HOUSEHOLD_ADDRESS.sub("7 Calculus", "8 Calculus") #: String
  RESERIALIZED_ADDRESS = HOUSEHOLD_ADDRESS.sub("ADR;TYPE=home:", "ADR;type=HOME;type=pref:") #: String
  OWN_ADDRESS = "ADR:;;1 Long Road;;;;" #: String
  HOUSEHOLD = ProTacts::Group.new(
    id: "kkkk", name: "Household", label: "Household", lines: [HOUSEHOLD_ADDRESS], members: ["aiden"],
  )
  LENT = [ProTacts::Contact::Inherited.new(group: HOUSEHOLD, position: 3, line: HOUSEHOLD_ADDRESS)].freeze

  def setup
    setup_sentry
  end

  def teardown
    teardown_sentry_test
  end

  def with_lines(*lines) = AIDEN.sub("END:VCARD\r\n", lines.map { "#{it}\r\n" }.join + "END:VCARD\r\n")

  def before(stored = AIDEN, birthday: nil, inherited: [])
    ProTacts::StoredContact.new(id: "aiden", stored: ProTacts::VCard.new(stored), birthday:, inherited:)
  end

  # The card a synced client submits: what it changed, with the marker
  # lines the contact it downloaded carries — naming the version of
  # the lines it was sent — in place of any it had
  # (Contact#lent_markers).
  def synced(card, contact)
    _, rest = ProTacts::VCard.new(card).extract("X-PT-LENT")
    rest.insert(contact.lent_markers).to_s
  end

  # The parts with the card as its bytes, so a test compares strings.
  def decompose(bytes, before: nil)
    stored, birthday, group_edits = ProTacts::EditedContact.new(ProTacts::VCard.new(bytes), before:).decomposed
    [stored.to_s, birthday, group_edits]
  end

  def group_edit(line) = ProTacts::EditedContact::GroupEdit.new(group_id: "kkkk", position: 3, line:)

  ## The birthday

  def test_a_modeled_birthday_leaves_the_card_for_the_model
    assert_equal [AIDEN, APRIL_12, []], decompose(with_lines("BDAY:1985-04-12"))
    assert_empty sentry_messages
  end

  def test_a_card_without_a_bday_keeps_a_birthday_no_client_was_sent
    month_only = ProTacts::Birthday.new(month: 4)

    assert_equal [AIDEN, month_only, []], decompose(AIDEN, before: before(birthday: month_only))
  end

  def test_a_card_without_a_bday_drops_a_birthday_the_client_was_sent
    assert_equal [AIDEN, nil, []], decompose(AIDEN, before: before(birthday: APRIL_12))
  end

  def test_an_unrecognized_bday_stays_in_the_card_and_is_reported
    submitted = with_lines("BDAY:1985-13")

    assert_equal [submitted, nil, []], decompose(submitted)
    assert_equal ["a submitted card carried a BDAY line the model does not take"], sentry_messages
  end

  def test_several_bday_lines_stay_in_the_card_and_are_reported
    submitted = with_lines("BDAY:1985-04-12", "BDAY:1986-05-13")

    assert_equal [submitted, nil, []], decompose(submitted)
    assert_equal ["a submitted card carried 2 BDAY lines"], sentry_messages
  end

  def test_a_write_dropping_a_bday_the_model_did_not_take_is_reported
    decompose(AIDEN, before: before(with_lines("BDAY:1985-13")))

    assert_equal ["a write dropped 1 BDAY line(s) the model did not take"], sentry_messages
  end

  def test_the_reports_go_once_however_often_it_is_decomposed
    edited = ProTacts::EditedContact.new(ProTacts::VCard.new(with_lines("BDAY:1985-13")), before: nil)
    2.times { edited.decomposed }

    assert_equal 1, sentry_messages.length
  end

  ## The lent lines

  def test_a_contact_in_no_group_is_stored_as_it_arrived
    submitted = with_lines(OWN_ADDRESS)

    assert_equal [submitted, nil, []], decompose(submitted, before: before)
  end

  # The marker is composed like the lines it versions and never
  # stored: a submission carrying one sheds it before anything is
  # read, exactly as its lent lines are struck — a marker naming a
  # group that lends nothing here included
  # (docs/plans/2026-11-03-a-version-marker-guards-lent-lines.md,
  # "Arrival").
  def test_a_submission_sheds_its_version_markers
    assert_equal [AIDEN, nil, []],
                 decompose(with_lines(HOUSEHOLD_ADDRESS, "X-PT-LENT:Household:abc123"), before: before(inherited: LENT))
    assert_equal [AIDEN, nil, []], decompose(with_lines("X-PT-LENT:Gone:abc123"), before: nil)
  end

  def test_an_untouched_lent_line_is_subtracted_and_asks_nothing
    contact = before(inherited: LENT)

    assert_equal [AIDEN, nil, []], decompose(synced(with_lines(HOUSEHOLD_ADDRESS), contact), before: contact)
    assert_empty sentry_messages
  end

  def test_a_reserialized_lent_line_is_still_untouched
    assert_equal [AIDEN, nil, []], decompose(with_lines(RESERIALIZED_ADDRESS), before: before(inherited: LENT))
  end

  def test_a_members_own_line_keeps_its_place_beside_a_lent_one
    own = AIDEN.sub("FN:Aiden\r\n", "#{OWN_ADDRESS}\r\nFN:Aiden\r\n")
    submitted = own.sub("END:VCARD\r\n", "#{HOUSEHOLD_ADDRESS}\r\nEND:VCARD\r\n")

    assert_equal [own, nil, []], decompose(submitted, before: before(own, inherited: LENT))
  end

  def test_an_edited_lent_line_is_an_edit_of_its_row
    contact = before(inherited: LENT)

    assert_equal [AIDEN, nil, [group_edit(EDITED_ADDRESS)]],
                 decompose(synced(with_lines(EDITED_ADDRESS), contact), before: contact)
  end

  def test_a_deleted_lent_line_is_a_removal_of_its_row
    contact = before(inherited: LENT)

    assert_equal [AIDEN, nil, [group_edit(nil)]], decompose(synced(AIDEN, contact), before: contact)
  end

  # The incident's own shape: a phone re-pushing its local book after
  # an OS update, holding a member card from before the group had its
  # address. No marker names the group's current lines, so the
  # missing line is not read as a deletion — the group keeps what it
  # lends — and the report is the diagnostic the silent wipe never had
  # (docs/plans/2026-11-03-a-version-marker-guards-lent-lines.md).
  def test_a_markerless_card_cannot_delete_a_lent_line
    assert_equal [AIDEN, nil, []], decompose(AIDEN, before: before(inherited: LENT))
    assert_equal ["a submitted card was not composed from the current lines of 1 of its groups; " \
                  "nothing was attributed to them"],
                 sentry_messages
  end

  # A stale marker is the same refusal, and the edit is not lost: the
  # line the card did carry stays in the member's own card, where an
  # unattributable line already lands, until a synced client
  # reconciles them.
  def test_a_stale_marker_leaves_the_edit_in_the_card
    submitted = with_lines(EDITED_ADDRESS, "X-PT-LENT:Household:stale")

    assert_equal [with_lines(EDITED_ADDRESS), nil, []], decompose(submitted, before: before(inherited: LENT))
  end

  # A marker reads back through its escapes: a label with a comma is
  # the label, and the card it rode in on may edit the group's lines.
  def test_a_marker_for_a_label_with_a_comma_is_current
    group = HOUSEHOLD.with(name: "Booles, the", label: "Booles, the")
    contact = before(inherited: [LENT.fetch(0).with(group:)])

    assert_includes contact.lent_markers.fetch(0), "Booles\\, the:"
    assert_equal [AIDEN, nil, [group_edit(nil)]], decompose(synced(AIDEN, contact), before: contact)
  end

  def test_two_candidates_for_one_lent_line_stay_in_the_card_and_are_reported
    contact = before(inherited: LENT)
    submitted = with_lines(EDITED_ADDRESS, OWN_ADDRESS)

    assert_equal [submitted, nil, []], decompose(synced(submitted, contact), before: contact)
    assert_equal ["a submitted card left 1 inherited line(s) with more than one line of that name to attribute them to"],
                 sentry_messages
  end

  def test_an_edit_no_group_may_hold_stays_in_the_card_and_is_reported
    contact = before(inherited: LENT)
    submitted = with_lines(HOUSEHOLD_ADDRESS.sub("ADR;TYPE=home:", "item1.ADR:"), "item1.X-ABLabel:dom")

    assert_equal [submitted, nil, []], decompose(synced(submitted, contact), before: contact)
    assert_equal ["a submitted card edited 1 inherited line(s) into a shape no group may hold"], sentry_messages
  end

  def test_the_birthday_and_the_lent_lines_leave_together
    assert_equal [AIDEN, APRIL_12, []],
                 decompose(with_lines(HOUSEHOLD_ADDRESS, "BDAY:1985-04-12"), before: before(inherited: LENT))
  end

  ## The lent notes

  HOUSEHOLD_NOTE = "NOTE:Gate code 1854. The dog is friendly\\, the goose is not." #: String
  NOTE_TEXT = "Gate code 1854. The dog is friendly, the goose is not." #: String
  NEIGHBOURS = ProTacts::Group.new(
    id: "nnnn", name: "Neighbours", label: "Neighbours", lines: [HOUSEHOLD_NOTE], members: ["aiden"],
  )
  LENT_NOTE = [ProTacts::Contact::Inherited.new(group: NEIGHBOURS, position: 1, line: HOUSEHOLD_NOTE)].freeze

  def note_card(text) = AIDEN.sub("END:VCARD\r\n", "NOTE:#{ProTacts::VCard.escape(text)}\r\nEND:VCARD\r\n")

  def neighbour_edit(line) = ProTacts::EditedContact::GroupEdit.new(group_id: "nnnn", position: 1, line:)

  # What Contact#vcard composes, PUT back, stores what was stored and
  # asks nothing of the group — the round trip the strong etag answer
  # stands on, and the one a client that touched nothing makes.
  def test_the_served_note_round_trips
    stored = note_card("Own note.")
    contact = before(stored, inherited: LENT_NOTE)
    served = synced(note_card("Own note.\n\nShared · Neighbours:\n#{NOTE_TEXT}"), contact)

    assert_equal [stored, nil, []], decompose(served, before: contact)
    assert_empty sentry_messages
  end

  # A person's whitespace between the member's text and a section is
  # not an edit: the blank line the composer writes is structure the
  # split tolerates the loss of.
  def test_whitespace_a_person_moved_is_not_an_edit
    stored = note_card("Own note.")
    served = note_card("Own note.\nShared · Neighbours:\n#{NOTE_TEXT}")

    assert_equal [stored, nil, []], decompose(served, before: before(stored, inherited: LENT_NOTE))
  end

  def test_an_edited_section_is_an_edit_of_its_row
    stored = note_card("Own note.")
    contact = before(stored, inherited: LENT_NOTE)
    served = synced(note_card("Own note.\n\nShared · Neighbours:\nBins go out on Tuesday."), contact)

    assert_equal [stored, nil, [neighbour_edit("NOTE:Bins go out on Tuesday.")]], decompose(served, before: contact)
  end

  # A refused group's edited section: the text cannot reach the group
  # and cannot be spliced into the member's own note without writing
  # section grammar into it, so the whole value stays on the member —
  # the mangle bargain, duplication rather than loss.
  def test_an_edited_section_of_a_refused_group_stays_whole_on_the_member
    served = note_card("Own note.\n\nShared · Neighbours:\nBins go out on Tuesday.")

    assert_equal [served, nil, []], decompose(served, before: before(note_card("Own note."), inherited: LENT_NOTE))
  end

  # The row receives a text value's escapes, the unit group_properties
  # holds — the same writer the editors use.
  def test_an_edited_section_escapes_what_the_row_receives
    stored = note_card("Own note.")
    contact = before(stored, inherited: LENT_NOTE)
    served = synced(note_card("Own note.\n\nShared · Neighbours:\nDog, friendly; goose, not."), contact)

    assert_equal(
      [stored, nil, [neighbour_edit("NOTE:Dog\\, friendly\\; goose\\, not.")]],
      decompose(served, before: contact),
    )
  end

  # A stored lent NOTE was read on its way in, so one that will not
  # read now is a broken assumption to raise on (Contact.lent_text)
  # rather than a section compared unequal to everything a client sent.
  def test_a_lent_note_that_will_not_read_raises
    stored = note_card("Own note.")
    served = note_card("Own note.\n\nShared · Neighbours:\n#{NOTE_TEXT}")
    lent = [ProTacts::Contact::Inherited.new(group: NEIGHBOURS, position: 1, line: "NOTE;=;:")]

    error = assert_raises(RuntimeError) { decompose(served, before: before(stored, inherited: lent)) }

    assert_equal "group nnnn lends a line that will not read", error.message
  end

  # One of two sections deleted, the other and the member's own kept:
  # the present section is attributed and the absent one is the
  # removal of its row.
  DOGWALKERS = ProTacts::Group.new(
    id: "dddd", name: "Dog walkers", label: "Dog walkers", lines: ["NOTE:Sunday mornings."], members: ["aiden"],
  )

  def test_a_deleted_section_is_a_removal_of_its_row
    stored = note_card("Own note.")
    served = note_card("Own note.\n\nShared · Neighbours:\n#{NOTE_TEXT}")
    lent = [
      *LENT_NOTE,
      ProTacts::Contact::Inherited.new(group: DOGWALKERS, position: 2, line: "NOTE:Sunday mornings."),
    ]

    contact = before(stored, inherited: lent)

    assert_equal(
      [stored, nil,
       [ProTacts::EditedContact::GroupEdit.new(group_id: "dddd", position: 2, line: nil)]],
      decompose(synced(served, contact), before: contact),
    )
  end

  # A member's text alone, header gone with the section, is the one
  # shape that cannot say whether the section was deleted or the
  # header was taken apart — the mangle, which propagates nothing
  # rather than guess a deletion.
  def test_a_note_left_as_the_members_own_alone_stays_whole
    stored = note_card("Own note.")
    contact = before(stored, inherited: LENT_NOTE)

    assert_equal [stored, nil, []], decompose(synced(stored, contact), before: contact)
    assert_equal 1, sentry_messages.length
  end

  # The cleared field: no NOTE came back at all, and every lent row
  # goes with the member's own text — believed of a client that
  # carried the marker naming the lines it was sent.
  def test_a_cleared_note_removes_every_lent_row
    contact = before(note_card("Own note."), inherited: LENT_NOTE)

    assert_equal [AIDEN, nil, [neighbour_edit(nil)]], decompose(synced(AIDEN, contact), before: contact)
  end

  # The same cleared field from a card no marker vouches for: the
  # member's own text goes — that is the card's own, and an
  # unconditional PUT means it — but the group's section is not
  # believed deleted by a client that never held it.
  def test_a_markerless_cleared_note_keeps_the_lent_rows
    assert_equal [AIDEN, nil, []], decompose(AIDEN, before: before(note_card("Own note."), inherited: LENT_NOTE))
  end

  # A client of the two-line shape sending back what macOS truncated
  # it to: the last NOTE, which composition put last — the group's. The
  # value with no header is exactly the lent text, which reads as that
  # section present and the member's own gone.
  def test_a_truncated_note_reads_as_the_kept_section
    contact = before(note_card("Own note."), inherited: LENT_NOTE)

    assert_equal [AIDEN, nil, []], decompose(synced(note_card(NOTE_TEXT), contact), before: contact)
    assert_empty sentry_messages
  end

  # Headerless text that is nothing any group lends: the mangle. The
  # whole value stays on the member, the group keeps what it lends,
  # and the arrival report says so.
  def test_an_unreadable_note_stays_whole_on_the_member_and_is_reported
    served = note_card("whatever a person typed")
    contact = before(note_card("Own note."), inherited: LENT_NOTE)

    assert_equal [served, nil, []], decompose(synced(served, contact), before: contact)
    assert_equal ["a submitted NOTE could not be read back into its sections; it stays on the member"],
                 sentry_messages
  end

  # The collision: the member's own text opens a line with the header,
  # and two sections claim one label.
  def test_two_sections_of_one_label_stay_whole_and_are_reported
    served = note_card("Shared · Neighbours:\nfirst\n\nShared · Neighbours:\n#{NOTE_TEXT}")
    contact = before(note_card("Own note."), inherited: LENT_NOTE)

    assert_equal [served, nil, []], decompose(synced(served, contact), before: contact)
    assert_equal 1, sentry_messages.length
  end

  # A nameless group's label is its id, and a group named the same
  # lends under it too: a section read under that label cannot say
  # which lent it, so nothing is attributed. The collision starves
  # the markers too — one label cannot key two — so the refusal
  # report speaks alongside the labels one.
  def test_two_groups_lending_under_one_label_are_not_attributed
    same_label = ProTacts::Group.new(
      id: "Neighbours", name: nil, label: "Neighbours", lines: ["NOTE:other"], members: ["aiden"],
    )
    lent = [*LENT_NOTE, ProTacts::Contact::Inherited.new(group: same_label, position: 2, line: "NOTE:other")]
    served = note_card("Own note.\n\nShared · Neighbours:\n#{NOTE_TEXT}")

    assert_equal [served, nil, []], decompose(served, before: before(note_card("Own note."), inherited: lent))
    assert_equal [
      "a submitted card was not composed from the current lines of 2 of its groups; nothing was attributed to them",
      "two of a contact's groups share a label, so its submitted NOTE cannot be attributed",
    ],
                 sentry_messages
  end

  # Foreign input, no lending: a client's two-NOTE card joins into one
  # value at the first line's position and is reported — joined rather
  # than refused, the invariant's answer to a card this server did not
  # compose.
  def test_two_own_note_lines_join_into_one_and_are_reported
    submitted = with_lines("NOTE:First", "NOTE:Second")

    assert_equal [with_lines("NOTE:First\\n\\nSecond"), nil, []], decompose(submitted, before: before)
    assert_equal ["a submitted card carried 2 NOTE lines"], sentry_messages
  end

  # The two halves at once: a lent line subtracted as a line and a
  # lent note as sections, the card that comes back holding neither.
  def test_lent_lines_and_sections_leave_together
    stored = note_card("Own note.")
    served = note_card("Own note.\n\nShared · Neighbours:\n#{NOTE_TEXT}")
      .sub("END:VCARD\r\n", "#{HOUSEHOLD_ADDRESS}\r\nEND:VCARD\r\n")

    assert_equal(
      [stored, nil, []],
      decompose(served, before: before(stored, inherited: [*LENT, *LENT_NOTE])),
    )
  end

  ## The round trip

  # Raw NOTE values heavy in what the round trip has to carry back:
  # escapes and the separators a client may leave bare, blank lines and
  # trailing line breaks the section split trims, and a line that reads
  # as a lent section's header.
  NOTE_PIECES = [
    "a", "b", " ", ",", "\\,", ";", "\\;", "\\\\", "\\n", "\\N",
    "\\nShared · Neighbours:\\n", "Shared · Dog walkers:",
  ].freeze #: Array[String]

  # A stored card for the round trips: the member's lines in any order
  # and either terminator, its own NOTE in any spelling the pieces
  # make, and its own ADR possibly byte-equal to the one a group lends.
  def stored_card(tc, pieces)
    note = tc.draw(optional(tuples(
      sampled_from(["NOTE", "NOTE;LANGUAGE=en", "note"]),
      arrays(sampled_from(pieces), max_size: 6).map(&:join),
    ).map { |name, value| "#{name}:#{value}" }))
    own = tc.draw(arrays(sampled_from([OWN_ADDRESS, HOUSEHOLD_ADDRESS, "TEL:+1 555 0100"]), max_size: 3))
    lines = [*own, *note].shuffle(random: Random.new(tc.draw(integers(min_value: 0, max_value: 1_000))))
    eol = tc.draw(sampled_from(["\r\n", "\n"]))
    ["BEGIN:VCARD", "VERSION:3.0", "FN:Aiden", *lines, "UID:aiden", "END:VCARD"].map { "#{it}#{eol}" }.join
  end

  # Whatever the member's card holds and whatever its groups lend, the
  # card Contact#vcard composes, PUT back untouched, stores the bytes it
  # was composed from and asks nothing of any group: the no-op a
  # syncing client makes on every pass, which must not move the etag or
  # log a change (RFC 6352 section 6.3.2.3).
  def test_a_served_card_put_back_stores_what_was_stored
    lendable = [*LENT, *LENT_NOTE,
                ProTacts::Contact::Inherited.new(group: DOGWALKERS, position: 2, line: "NOTE:Sunday mornings.")]
    Hegel.test(test_cases: 1_000) do |tc|
      stored = stored_card(tc, NOTE_PIECES)
      inherited = tc.draw(sets(sampled_from(lendable), max_size: 3)).to_a.sort_by(&:position)
      birthday = tc.draw(optional(just(APRIL_12)))
      contact = before(stored, birthday:, inherited:)

      assert_equal [stored, birthday, []], decompose(contact.vcard.to_s, before: contact)
      assert_empty sentry_messages
    end
  end

  # An edit of one group's section asks that group for the new text
  # and leaves the member's own NOTE as it was stored, byte for byte:
  # nobody edited it, so rewriting it would change what the member
  # holds on a write about the group. Member text here holds no line
  # that reads as a header, which would be the mangle instead.
  def test_an_edited_section_leaves_the_members_note_as_stored
    pieces = NOTE_PIECES.reject { it.include?("Shared") }
    Hegel.test(test_cases: 1_000) do |tc|
      stored = stored_card(tc, pieces)
      text = tc.draw(from_regex("[a-z ,;]{0,12}[a-z]", fullmatch: true))
      tc.assume(text != NOTE_TEXT)
      lent = [*LENT_NOTE, *tc.draw(optional(just(LENT.fetch(0))))]
      contact = before(stored, inherited: lent)
      edited = ProTacts::Contact::Inherited.new(group: NEIGHBOURS, position: 1, line: "NOTE:#{ProTacts::VCard.escape(text)}")
      submitted = synced(before(stored, inherited: [edited, *lent.drop(1)]).vcard.to_s, contact)

      assert_equal [stored, nil, [neighbour_edit(edited.line)]], decompose(submitted, before: contact)
    end
  end
end
