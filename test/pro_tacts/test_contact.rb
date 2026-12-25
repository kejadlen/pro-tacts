require_relative "../test_helper"
require_relative "../photo_card"

require "base64"
require "digest"

require "pro_tacts/listed_contact"
require "pro_tacts/stored_contact"
require "pro_tacts/vcard"

class ContactTest < Minitest::Test
  include Sentry::TestHelper
  include SentryMessages

  CARD = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nEND:VCARD\r\n"

  STRUCTURED = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Ada Lovelace\r\nN:Lovelace;Ada;;;\r\n" \
    "TEL;TYPE=mobile:+1-555-0100\r\nTEL;TYPE=work:+1-555-0199\r\n" \
    "EMAIL;TYPE=home:ada@example.com\r\n" \
    "ADR;TYPE=home:;;12 Analytical Way;London;England;NW1 1AA;United Kingdom\r\n" \
    "NOTE:Countess\\, mathematician.\r\nUID:ada\r\nEND:VCARD\r\n"

  # The production shapes (see the class comment): a modeled birthday
  # passes a BDAY-free card beside a Birthday, a fallback case
  # passes a card carrying an unmodeled BDAY beside nil — no stored
  # card ever carries a BDAY the model recomposes — and inheritance
  # defaults to none, the shape of every contact in no group.
  # Inherited lines are given as bare strings and lent by GROUP, the
  # group a composed row is marked with; a test that needs a second
  # lender passes its own.
  GROUP = ProTacts::Group.new(id: "nous", name: "Booles", label: "Booles", lines: [], members: ["aiden"]) #: ProTacts::Group

  def contact(bytes = CARD, id: "aiden", birthday: nil, inherited: [], group: GROUP)
    lent = inherited.each_with_index.map { |line, position| ProTacts::Contact::Inherited.new(group:, position:, line:) }
    ProTacts::StoredContact.new(id:, stored: ProTacts::VCard.new(bytes), birthday:, inherited: lent)
  end

  # The decode's refusal reports (see #photo); the transport this pins
  # holds it for the assertions below, and teardown clears it.
  def setup
    setup_sentry
  end

  def teardown
    teardown_sentry_test
  end

  def test_the_etag_hashes_the_card
    assert_equal %("#{Digest::SHA256.hexdigest(CARD)}"), contact.etag
  end

  # The etag hashes the composed card, not the stored one, so it moves
  # when a birthday moves even though the bytes on disk do not.
  def test_the_etag_hashes_the_composed_card
    birthday = ProTacts::Birthday.new(year: 1985, month: 12, day: 10)
    composed = CARD.sub("END:VCARD\r\n", "BDAY:1985-12-10\r\nEND:VCARD\r\n")

    assert_equal %("#{Digest::SHA256.hexdigest(composed)}"), contact(CARD, birthday:).etag
  end

  def test_the_etag_moves_with_the_card
    etag = contact.etag

    assert_equal etag, contact.etag
    refute_equal etag, contact(CARD.sub("Aiden", "Aiden Smith")).etag
  end

  # The same card under two ids is two contacts with the same etag: the
  # etag is about the bytes a client downloads, and the id is not in them.
  def test_the_etag_ignores_the_id
    assert_equal contact(id: "aiden").etag, contact(id: "znorth").etag
  end

  def test_ids_outside_the_href_charset_raise
    ["John Smith", "../etc/passwd", "a/b", ""].each do |id|
      error = assert_raises(ArgumentError) { contact(id:) }

      assert_equal "invalid contact id: #{id}", error.message
    end
  end

  def test_uuids_and_slugs_are_ids
    %w[AB12C345-6789-0DEF-1234-567890ABCDEF aiden znorth_2].each do |id|
      assert_equal id, contact(id:).id
    end
  end

  # The parse is lazy so the serving paths never pay it: ctag and the
  # listings build a contact per row without reading structure, and a
  # card that will not parse is still served byte for byte.
  def test_making_a_contact_never_parses_the_card
    assert_equal "aiden", contact("not a vCard at all").id
  end

  def test_reads_the_name
    assert_equal "Ada Lovelace", contact(STRUCTURED).name
  end

  def test_inspect_shows_the_id_and_name_and_not_the_card
    assert_equal %(#<ProTacts::Contact id="aiden" name="Aiden">), contact.inspect
  end

  def test_inspect_without_a_name_shows_only_the_id
    bare = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:none\r\nEND:VCARD\r\n"

    assert_equal %(#<ProTacts::Contact id="aiden">), contact(bare).inspect
  end

  def test_reads_the_name_components
    assert_equal ["Lovelace", "Ada", nil, nil, nil], contact(STRUCTURED).name_components
  end

  def test_reads_the_nickname
    nicknamed = CARD.sub("FN:Aiden\r\n", "FN:Aiden\r\nNICKNAME:Red\r\n")

    assert_equal "Red", contact(nicknamed).nickname
    assert_nil contact(CARD).nickname
  end

  def test_reads_the_organization
    employed = CARD.sub("FN:Aiden\r\n", "FN:Aiden\r\nORG:Calculus Close Co\r\n")

    assert_equal "Calculus Close Co", contact(employed).organization
    assert_nil contact(CARD).organization
  end

  # X-ABShowAs:COMPANY is Apple's flag for a card shown as a company
  # rather than a person, and it is display's fact alone: a person
  # carries ORG without it.
  def test_reads_whether_the_card_shows_as_a_company
    company = CARD.sub("FN:Aiden\r\n", "FN:Aiden\r\nX-ABShowAs:COMPANY\r\n")
    employed = CARD.sub("FN:Aiden\r\n", "FN:Aiden\r\nORG:Calculus Close Co\r\n")

    assert contact(company).company?
    refute contact(employed).company?
    refute contact(CARD).company?
  end

  def test_values_come_back_unescaped
    escaped = STRUCTURED.sub("FN:Ada Lovelace", "FN:Ada\\, Countess of Lovelace")

    assert_equal "Ada, Countess of Lovelace", contact(escaped).name
  end

  def test_reads_every_phone_with_its_types
    assert_equal [["+1-555-0100", ["mobile"]], ["+1-555-0199", ["work"]]],
      contact(STRUCTURED).phones.map { [it.value, it.types] }
  end

  def test_a_phone_keeps_every_type_but_voice_and_pref
    apple = STRUCTURED.sub("TEL;TYPE=work:", "TEL;TYPE=work,fax;type=VOICE;type=pref:")

    assert_equal %w[work fax], contact(apple).phones.fetch(1).types
  end

  # The label is the `X-ABLabel` sharing the phone's property group — a
  # different line than the row it describes — and the types are a
  # different fact: a row can carry both, and the label wins
  # (docs/plans/2026-09-18-phone-labels.md). A row with no such line
  # reads its types as its label.
  def test_reads_a_phones_label_off_the_line_sharing_its_group
    labeled = STRUCTURED.sub(
      "TEL;TYPE=work:+1-555-0199\r\n",
      "item1.TEL;TYPE=work:+1-555-0199\r\nitem1.X-ABLabel:Google Voice\r\n",
    )

    phones = contact(labeled).phones
    assert_equal "mobile", phones.fetch(0).label
    assert_equal "Google Voice", phones.fetch(1).label
    assert_equal %w[work], phones.fetch(1).types
  end

  # A group name compares without case, so a label spelt `ITEM1.` names
  # `item1.TEL`, as the editor and the import pair them.
  def test_a_phones_label_reads_whatever_case_its_group_is_spelt_in
    labeled = STRUCTURED.sub(
      "TEL;TYPE=work:+1-555-0199\r\n",
      "item1.TEL;TYPE=work:+1-555-0199\r\nITEM1.X-ABLabel:Google Voice\r\n",
    )

    assert_equal "Google Voice", contact(labeled).phones.fetch(1).label
  end

  def test_a_phone_in_a_group_with_no_labeling_line_reads_its_types
    grouped = STRUCTURED.sub("TEL;TYPE=work:", "item2.TEL;TYPE=work:")

    assert_equal %w[mobile work], contact(grouped).phones.map(&:label)
  end

  # Emails and addresses read the label beside them as a phone does,
  # and Apple's wrapped vocabulary reads as its word
  # (docs/plans/2026-10-22-a-row-edits-its-label.md).
  def test_an_email_and_an_address_read_their_labels
    labeled = STRUCTURED
      .sub(/^EMAIL[^\r]*/) { "item3.#{it}\r\nitem3.X-ABLabel:_$!<Other>!$_" }
      .sub(/^ADR[^\r]*/) { "item4.#{it}\r\nitem4.X-ABLabel:lab" }
    contact = contact(labeled)

    assert_equal "Other", contact.emails.fetch(0).label
    assert_equal "lab", contact.addresses.fetch(0).label
  end

  # Each phone carries the line it was read from — the address a save
  # names the row by, and the bytes a value-only edit spares. The digest
  # is over the served card's line; composition only inserts the BDAY
  # before END, so it names the stored card's line too.
  def test_every_phone_carries_the_line_it_was_read_from
    with_birthday = ProTacts::Birthday.new(year: 1985, month: 12, day: 10)
    phones = contact(STRUCTURED, birthday: with_birthday).phones

    assert_equal ["TEL;TYPE=mobile:+1-555-0100\r\n", "TEL;TYPE=work:+1-555-0199\r\n"],
      phones.map { it.line.verbatim }
    assert_equal Digest::SHA256.hexdigest("TEL;TYPE=mobile:+1-555-0100\r\n"),
      phones.first.line.digest
  end

  # A line that would not read is a row no form can address. It stays
  # in the card's lines, served from its bytes.
  def test_a_phone_line_that_would_not_read_is_no_phone
    broken = STRUCTURED.sub("TEL;TYPE=mobile:+1-555-0100\r\n", "TEL;=;:+1-555-0100\r\n")

    assert_equal [["+1-555-0199", ["work"]]], contact(broken).phones.map { [it.value, it.types] }
    assert contact(broken).vcard.lines.any? { it.names?("TEL") && it.property.nil? }
  end

  def test_reads_email
    emails = contact(STRUCTURED).emails
    assert_equal 1, emails.length
    assert_equal "ada@example.com", emails.fetch(0).value
    assert_equal ["home"], emails.fetch(0).types
  end

  def test_an_emails_types_skip_internet_and_pref
    apple = STRUCTURED.sub("EMAIL;TYPE=home:", "EMAIL;type=INTERNET;type=pref;type=HOME:")

    assert_equal ["home"], contact(apple).emails.fetch(0).types
  end

  def test_an_email_typed_only_internet_and_pref_has_no_types
    apple = STRUCTURED.sub("EMAIL;TYPE=home:", "EMAIL;type=INTERNET;type=pref:")

    assert_empty contact(apple).emails.fetch(0).types
  end

  def test_every_email_carries_the_line_it_was_read_from
    email = contact(STRUCTURED).emails.fetch(0)

    assert_equal "EMAIL;TYPE=home:ada@example.com\r\n", email.line.verbatim
    assert_equal Digest::SHA256.hexdigest("EMAIL;TYPE=home:ada@example.com\r\n"),
      email.line.digest
  end

  def test_an_email_line_that_would_not_read_is_no_email
    broken = STRUCTURED.sub("EMAIL;TYPE=home:ada@example.com\r\n", "EMAIL;=;:ada@example.com\r\n")

    assert_empty contact(broken).emails
    assert contact(broken).vcard.lines.any? { it.names?("EMAIL") && it.property.nil? }
  end

  def test_reads_a_signal_handle_under_its_service
    signal = STRUCTURED.sub("UID:", "item1.IMPP;X-SERVICE-TYPE=signal:x-apple:ada.42\r\nUID:")
    message = contact(signal).handles.fetch(0)

    assert_equal ["signal", "ada.42", "x-apple"], [message.service, message.value, message.scheme]
    assert_equal "item1.IMPP;X-SERVICE-TYPE=signal:x-apple:ada.42\r\n", message.line.verbatim
  end

  # A service with a scheme of its own keeps it, and one the card
  # names no service for has none.
  def test_a_handle_keeps_its_own_scheme
    xmpp = STRUCTURED.sub("UID:", "IMPP:xmpp:ada@example.com\r\nUID:")

    message = contact(xmpp).handles.fetch(0)
    assert_equal [nil, "ada@example.com", "xmpp"], [message.service, message.value, message.scheme]
  end

  def test_an_impp_with_no_scheme_or_no_handle_is_no_handle
    bare = STRUCTURED.sub("UID:", "IMPP;X-SERVICE-TYPE=signal:ada.42\r\nIMPP:x-apple:\r\nUID:")

    assert_empty contact(bare).handles
  end

  def test_reads_an_address_as_its_seven_components
    address = contact(STRUCTURED).addresses.fetch(0)
    assert_nil address.po_box
    assert_nil address.extended
    assert_equal "12 Analytical Way", address.street
    assert_equal "London", address.locality
    assert_equal "England", address.region
    assert_equal "NW1 1AA", address.postal_code
    assert_equal "United Kingdom", address.country
    assert_equal ["home"], address.types
  end

  def test_an_address_keeps_every_type_but_pref
    apple = STRUCTURED.sub("ADR;TYPE=home:", "ADR;type=HOME;type=pref;type=POSTAL:")

    assert_equal %w[home postal], contact(apple).addresses.fetch(0).types
  end

  def test_every_address_carries_the_line_it_was_read_from
    address = contact(STRUCTURED).addresses.fetch(0)

    assert_equal "ADR;TYPE=home:;;12 Analytical Way;London;England;NW1 1AA;United Kingdom\r\n",
      address.line.verbatim
    assert_equal Digest::SHA256.hexdigest(
      "ADR;TYPE=home:;;12 Analytical Way;London;England;NW1 1AA;United Kingdom\r\n",
    ), address.line.digest
  end

  def test_an_adr_line_that_would_not_read_is_no_address
    broken = STRUCTURED.sub(
      "ADR;TYPE=home:;;12 Analytical Way;London;England;NW1 1AA;United Kingdom\r\n",
      "ADR;=;:;;12 Analytical Way\r\n",
    )

    assert_empty contact(broken).addresses
    assert contact(broken).vcard.lines.any? { it.names?("ADR") && it.property.nil? }
  end

  # A blank position and one past the end of the value read the same:
  # neither says anything the card did not.
  def test_address_components_beyond_the_value_are_nil
    short = STRUCTURED.sub(
      "ADR;TYPE=home:;;12 Analytical Way;London;England;NW1 1AA;United Kingdom",
      "ADR:;;12 Analytical Way",
    )
    address = contact(short).addresses.fetch(0)

    assert_nil address.locality
    assert_nil address.region
    assert_nil address.postal_code
    assert_nil address.country
  end

  # An empty value carries nothing a missing property would not, so
  # the accessors read one as the other: FN:, NOTE:, TEL:, and EMAIL:
  # come back absent, and an ADR blank throughout is no address.
  def test_empty_values_read_as_absent
    empty = STRUCTURED.sub("FN:Ada Lovelace", "FN:")
      .sub("TEL;TYPE=mobile:+1-555-0100", "TEL;TYPE=mobile:")
      .sub("TEL;TYPE=work:+1-555-0199", "TEL;TYPE=work:")
      .sub("EMAIL;TYPE=home:ada@example.com", "EMAIL;TYPE=home:")
      .sub("ADR;TYPE=home:;;12 Analytical Way;London;England;NW1 1AA;United Kingdom", "ADR;TYPE=home:;")
      .sub("NOTE:Countess\\, mathematician.", "NOTE:")

    contact = contact(empty)
    assert_nil contact.name
    assert_empty contact.phones
    assert_empty contact.emails
    assert_empty contact.addresses
    assert_empty contact.notes
  end

  # The birthday is the model held beside the card, not a parse of
  # the card it composes into — the reader returns the store's fact.
  def test_the_birthday_is_the_one_held_beside_the_card
    birthday = ProTacts::Birthday.new(year: 1985, month: 12, day: 10)

    assert_equal birthday, contact(STRUCTURED, birthday:).birthday
  end

  # Immediately before END:VCARD.
  def test_the_served_card_composes_the_birthday_in
    birthday = ProTacts::Birthday.new(year: 1985, month: 12, day: 10)
    composed = STRUCTURED.sub("END:VCARD\r\n", "BDAY:1985-12-10\r\nEND:VCARD\r\n")

    assert_equal composed, contact(STRUCTURED, birthday:).vcard.to_s
  end

  # A birthday with no wire form — the shapes no client renders —
  # composes nothing, and the stored card serves exactly as it is.
  def test_a_birthday_with_no_wire_form_leaves_the_card_as_stored
    year_alone = ProTacts::Birthday.new(year: 1985)

    assert_equal STRUCTURED, contact(STRUCTURED, birthday: year_alone).vcard.to_s
  end

  # A BDAY in a spelling the model does not recompose stays in the card
  # verbatim; the reader answers nil over it, and showing it as stored
  # is the substrate's job (Contact#birthday_label).
  def test_an_unmodeled_birthday_spelling_reads_nil
    unmodeled = STRUCTURED.sub("END:VCARD\r\n", "BDAY:not-a-date\r\nEND:VCARD\r\n")

    assert_nil contact(unmodeled).birthday
  end

  ## Display

  # Initials come from the structured N property (given + family),
  # not a guess at word boundaries in the free-text FN.
  def test_initials_come_from_the_structured_name
    assert_equal "AL", contact(STRUCTURED).initials
  end

  # A card with no N at all — an organization's own entry, say — falls
  # back to one first letter of FN.
  def test_initials_fall_back_to_the_display_name_with_no_n_property
    no_n = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Riverside Elementary\r\nUID:office\r\nEND:VCARD\r\n"

    assert_equal "R", contact(no_n).initials
  end

  def test_initials_fall_back_to_the_id_when_there_is_no_name_at_all
    bare = contact("BEGIN:VCARD\r\nVERSION:3.0\r\nUID:zz9\r\nEND:VCARD\r\n", id: "znorth")

    assert_equal "", bare.initials
    assert_equal "Z", ProTacts::ListedContact.new(bare, photo: false).initials
  end

  # A blank FN is no name — empty values read as absent (see
  # Contact) — so initials fall back to the id like any nameless card.
  def test_initials_of_a_blank_name_fall_back_to_the_id
    blank = contact("BEGIN:VCARD\r\nVERSION:3.0\r\nFN:\r\nUID:b\r\nEND:VCARD\r\n")

    assert_equal "", blank.initials
    assert_equal "A", ProTacts::ListedContact.new(blank, photo: false).initials
  end

  # N with only one of given/family present (a mononym, or a card that
  # only bothered with a family name) still gives one initial rather
  # than raising on the missing half.
  def test_initials_from_a_partial_n_property
    family_only = STRUCTURED.sub("N:Lovelace;Ada;;;", "N:Lovelace;;;;")

    assert_equal "L", contact(family_only).initials
  end

  def test_labels_the_birthday
    birthday = ProTacts::Birthday.new(year: 1985, month: 12, day: 10)

    assert_equal "December 10, 1985", contact(STRUCTURED, birthday:).birthday_label
  end

  # RFC 2426 section 3.1.5 lets BDAY carry a date-time, and a client is
  # free to send one; the display reads only the date part of a bare
  # value it meets — the same drop the write path makes on the way in
  # (Birthday.from_property).
  def test_a_birthday_with_a_time_component_still_formats
    with_time = STRUCTURED.sub("END:VCARD\r\n", "BDAY:1985-12-10T00:00:00Z\r\nEND:VCARD\r\n")

    assert_equal "December 10, 1985", contact(with_time).birthday_label
  end

  # Apple's 1604-sentinel spelling for "no year on file" (see
  # ProTacts::Birthday), the model shape the served card carries.
  def test_a_birthday_with_no_year_omits_one
    birthday = ProTacts::Birthday.new(month: 12, day: 10)

    assert_equal "December 10", contact(STRUCTURED, birthday:).birthday_label
  end

  # A month-day spelling still in a card rather than the model: a write
  # moves it out, and display reads it the way a write would
  # (Birthday::MONTH_AND_DAY), not as the stored string.
  def test_a_reduced_no_year_birthday_displays_its_day
    reduced = STRUCTURED.sub("END:VCARD\r\n", "BDAY:--12-10\r\nEND:VCARD\r\n")

    assert_equal "December 10", contact(reduced).birthday_label
  end

  # The undashed variant of the reduced spelling.
  def test_an_undashed_reduced_no_year_birthday_displays_its_day
    basic = STRUCTURED.sub("END:VCARD\r\n", "BDAY:--1210\r\nEND:VCARD\r\n")

    assert_equal "December 10", contact(basic).birthday_label
  end

  # Calendar-nonsense in the reduced spelling, rendered as the day it
  # names like the modeled one below.
  def test_a_calendar_nonsense_reduced_no_year_birthday_renders_its_components
    nonsense = STRUCTURED.sub("END:VCARD\r\n", "BDAY:--02-30\r\nEND:VCARD\r\n")

    assert_equal "February 30", contact(nonsense).birthday_label
  end

  # A line stored before the model read VALUE=date still carries it,
  # and displays as the date it names.
  def test_a_stored_value_date_birthday_displays_its_date
    stored = STRUCTURED.sub("END:VCARD\r\n", "BDAY;value=date:1985-12-10\r\nEND:VCARD\r\n")

    assert_equal "December 10, 1985", contact(stored).birthday_label
  end

  def test_a_birthday_that_will_not_parse_is_shown_as_stored
    unparseable = STRUCTURED.sub("END:VCARD\r\n", "BDAY:not-a-date\r\nEND:VCARD\r\n")

    assert_equal "not-a-date", contact(unparseable).birthday_label
  end

  # Well-shaped but calendar-nonsense: the model checks component
  # ranges, not the calendar, and rendering is calendar-free — the
  # prose names the day it says rather than refusing to display.
  def test_a_calendar_nonsense_birthday_renders_its_components
    nonsense = ProTacts::Birthday.new(year: 1985, month: 2, day: 30)

    assert_equal "February 30, 1985", contact(STRUCTURED, birthday: nonsense).birthday_label
  end

  # The partial shapes no client renders still display: every form
  # the grammar admits has Birthday#to_s's one prose.
  def test_the_partial_shapes_display_their_components
    year_month = STRUCTURED.sub("END:VCARD\r\n", "BDAY:1985-10\r\nEND:VCARD\r\n")
    year = STRUCTURED.sub("END:VCARD\r\n", "BDAY:1985\r\nEND:VCARD\r\n")
    month = STRUCTURED.sub("END:VCARD\r\n", "BDAY:--07\r\nEND:VCARD\r\n")
    day = STRUCTURED.sub("END:VCARD\r\n", "BDAY:---04\r\nEND:VCARD\r\n")

    assert_equal "October 1985", contact(year_month).birthday_label
    assert_equal "1985", contact(year).birthday_label
    assert_equal "July", contact(month).birthday_label
    assert_equal "4", contact(day).birthday_label
  end

  def test_a_card_with_no_birthday_labels_none
    bare = "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:bare\r\nEND:VCARD\r\n"

    assert_nil contact(bare).birthday_label
  end

  ## Inherited lines

  # The group's lines land between the stored card and the composed
  # birthday — stored + inherited + birthday — so the card a client
  # downloads carries everything in one fixed order.
  def test_the_served_card_composes_inherited_lines_before_the_birthday
    birthday = ProTacts::Birthday.new(year: 1985, month: 12, day: 10)
    lent = [
      "ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom",
      "TEL;TYPE=home:+44 20 5555 0100",
    ]
    composed = STRUCTURED.sub(
      "END:VCARD\r\n",
      "ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom\r\n" \
      "TEL;TYPE=home:+44 20 5555 0100\r\n" \
      "BDAY:1985-12-10\r\n" \
      "X-PT-LENT:Booles:#{ProTacts::Contact.lent_version(GROUP, lent)}\r\n" \
      "END:VCARD\r\n",
    )

    assert_equal composed, contact(STRUCTURED, birthday:, inherited: lent).vcard.to_s
  end

  # The version names the lines and the group's label, not the
  # group's id: two groups lending the same lines under one label
  # version alike — the marker must name the same state from every
  # member — and it moves when a line or the label moves
  # (docs/plans/2026-11-03-a-version-marker-guards-lent-lines.md,
  # "The marker").
  def test_a_lent_version_names_the_lines_and_label_not_the_group
    lines = ["ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom", "NOTE:Gate code 1854."]
    version = ProTacts::Contact.lent_version(GROUP, lines)

    assert_equal version, ProTacts::Contact.lent_version(GROUP.with(id: "zzzz"), lines)
    refute_equal version, ProTacts::Contact.lent_version(GROUP, [lines.fetch(0), "NOTE:Gate code 9999."])
    refute_equal version, ProTacts::Contact.lent_version(GROUP, lines.reverse)
    refute_equal version, ProTacts::Contact.lent_version(GROUP.with(name: "Boolean", label: "Boolean"), lines)
  end

  # One marker per lending group, however many lines it lends, and
  # the label escaped as a text value so that a person's comma reads
  # back as theirs.
  def test_one_marker_per_lending_group_escapes_its_label
    other = GROUP.with(id: "dogs", name: "Walks, Sundays", label: "Walks, Sundays")
    lent = [
      ProTacts::Contact::Inherited.new(group: GROUP, position: 0, line: "TEL;TYPE=home:+44 20 5555 0100"),
      ProTacts::Contact::Inherited.new(group: GROUP, position: 1, line: "NOTE:Gate code 1854."),
      ProTacts::Contact::Inherited.new(group: other, position: 0, line: "NOTE:Sunday mornings."),
    ]
    contact = ProTacts::StoredContact.new(id: "aiden", stored: ProTacts::VCard.new(CARD), birthday: nil, inherited: lent)

    assert_equal(
      [
        "X-PT-LENT:Booles:#{ProTacts::Contact.lent_version(GROUP, lent.first(2).map(&:line))}",
        "X-PT-LENT:Walks\\, Sundays:#{ProTacts::Contact.lent_version(other, ["NOTE:Sunday mornings."])}",
      ],
      contact.lent_markers,
    )
  end

  # The marker is the server's punctuation, not a fact about the
  # contact: the composed card carries it, and nothing that reads the
  # card's properties — a screen, an import's comparison — sees it.
  def test_properties_leave_out_the_version_marker
    contact = contact(CARD, inherited: ["TEL;TYPE=home:+44 20 5555 0100"])

    assert_includes contact.vcard.to_s, "X-PT-LENT:"
    refute contact.properties.any? { it.name.casecmp?("X-PT-LENT") }
  end

  # An empty inheritance is insert's own no-op.
  def test_a_contact_in_no_group_serves_its_stored_bytes_and_etag
    card = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:aiden\r\nEND:VCARD\r\n"

    assert_equal card, contact(card, inherited: []).vcard.to_s
    assert_equal ProTacts::Contact.etag_for(ProTacts::VCard.new(card)), contact(card).etag
  end

  # Inherited lines are card contents like any other: a group's number
  # is a phone on the member's card.
  def test_the_accessors_read_inherited_lines
    card = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:aiden\r\nEND:VCARD\r\n"

    assert_equal "+44 20 5555 0100", contact(card, inherited: ["TEL;TYPE=home:+44 20 5555 0100"]).phones.first&.value
  end

  # Which lines a group lends is the composed card's own question:
  # a row a screen marks as shared asks it per line, and a line the
  # stored card carries answers nil however much it looks inherited.
  def test_a_line_names_the_group_that_lends_it
    lent = "ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom"
    contact = contact(STRUCTURED, inherited: [lent])
    addresses = contact.addresses

    assert_equal 2, addresses.size
    assert_nil addresses.fetch(0).lent_by
    assert_equal GROUP, addresses.fetch(1).lent_by
  end

  # The member's own spelling of a line its group also lends — an
  # address already on the card when its holder joined: the stored
  # copy reads as the member's own and only the composed one names
  # the group, where a match on bytes named the group over both and
  # the member's own address read as the group's.
  def test_a_line_the_stored_card_spells_as_its_group_does_reads_as_its_own_first
    lent = "ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom"
    same = STRUCTURED.sub("ADR;TYPE=home:;;12 Analytical Way;London;England;NW1 1AA;United Kingdom", lent)
    contact = contact(same, inherited: [lent])
    addresses = contact.addresses

    assert_equal 2, addresses.size
    assert_nil addresses.fetch(0).lent_by
    assert_equal GROUP, addresses.fetch(1).lent_by
  end

  # A lent NOTE composes into the member's own as one value — the
  # served card carries one NOTE, not two, because macOS keeps only
  # the last of two and a PUT would store the truncation
  # (docs/plans/2026-09-25-one-note-per-contact.md). The member's own
  # text first, the group's as a section after it, at the member's own
  # NOTE position.
  def test_a_lent_note_composes_into_the_members_own
    contact = contact(STRUCTURED, inherited: ["NOTE:Gate code 1854."])

    assert_equal(
      STRUCTURED.sub(
        "NOTE:Countess\\, mathematician.\r\n",
        "NOTE:Countess\\, mathematician.\\n\\nShared · Booles:\\nGate code 1854.\r\n",
      ).sub("END:VCARD\r\n", "#{contact.lent_markers.fetch(0)}\r\nEND:VCARD\r\n"),
      contact.vcard.to_s,
    )
  end

  # Every write that stores a lent line reads it first, so one that
  # will not read is a broken assumption to raise on rather than a
  # section to skip as though the group lent nothing.
  def test_a_lent_note_that_will_not_read_raises
    error = assert_raises(RuntimeError) { contact(STRUCTURED, inherited: ["NOTE;=;:"]).vcard }

    assert_equal "group nous lends a line that will not read", error.message
  end

  # A member with no note of its own serves the section alone, the
  # one NOTE inserted before END:VCARD the way a lent line is.
  def test_a_member_with_no_note_of_its_own_serves_the_section_alone
    contact = contact(CARD, inherited: ["NOTE:Gate code 1854."])

    assert_equal(
      CARD.sub(
        "END:VCARD\r\n",
        "NOTE:Shared · Booles:\\nGate code 1854.\r\n#{contact.lent_markers.fetch(0)}\r\nEND:VCARD\r\n",
      ),
      contact.vcard.to_s,
    )
  end

  # Nothing lent that is a note, and the member's own NOTE serves as
  # its bytes lie — the editor's whole safety, and the reason #composed_note
  # answers nil over an empty one. What else the group lends composes
  # as lines around it.
  def test_a_contact_whose_groups_lend_no_note_serves_its_own_note_bytes
    contact = contact(STRUCTURED, inherited: ["TEL;TYPE=home:+44 20 5555 0100"])
    composed = contact.vcard.to_s

    assert_equal(
      STRUCTURED.sub(
        "END:VCARD\r\n",
        "TEL;TYPE=home:+44 20 5555 0100\r\n#{contact.lent_markers.fetch(0)}\r\nEND:VCARD\r\n",
      ),
      composed,
    )
    assert_includes composed, "NOTE:Countess\\, mathematician.\r\n"
  end

  # The composed NOTE stands at the member's own NOTE position — a
  # lent line's position is insert's, before END:VCARD, and the
  # birthday lands after everything else.
  def test_the_composed_note_lands_at_the_members_own_note_position
    birthday = ProTacts::Birthday.new(year: 1985, month: 12, day: 10)
    lent = ["ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom", "NOTE:Gate code 1854."]
    composed = STRUCTURED.sub(
      "NOTE:Countess\\, mathematician.\r\n",
      "NOTE:Countess\\, mathematician.\\n\\nShared · Booles:\\nGate code 1854.\r\n",
    ).sub(
      "END:VCARD\r\n",
      "ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom\r\n" \
      "BDAY:1985-12-10\r\n" \
      "X-PT-LENT:Booles:#{ProTacts::Contact.lent_version(GROUP, lent)}\r\n" \
      "END:VCARD\r\n",
    )

    assert_equal composed, contact(STRUCTURED, birthday:, inherited: lent).vcard.to_s
  end

  # The joined line matches nothing by bytes — neither the member's
  # own nor what a group lends — so a screen marking a note's
  # provenance reads the stored card and the inheritance, not the
  # composed value (Admin::ContactCard's note rows; a Note carries no
  # lent_by for the asking).
  def test_the_composed_note_names_no_group
    contact = contact(STRUCTURED, inherited: ["NOTE:Gate code 1854."])
    notes = contact.notes

    assert_equal 1, notes.size
    assert_equal ["Countess, mathematician."], contact.own.notes.map { it.value }
  end

  def test_unescapes_notes
    assert_equal ["Countess, mathematician."], contact(STRUCTURED).notes.map { it.value }
  end

  def test_properties_are_the_parsed_card
    properties = contact(STRUCTURED).properties

    assert_equal "BEGIN", properties.fetch(0).name
    assert properties.any? { it.name.casecmp?("TEL") }
  end

  def test_attributes_with_no_data_are_nil_or_empty
    bare = contact("BEGIN:VCARD\r\nVERSION:3.0\r\nUID:bare\r\nEND:VCARD\r\n")

    assert_nil bare.name
    assert_nil bare.name_components
    assert_nil bare.nickname
    assert_empty bare.phones
    assert_empty bare.emails
    assert_empty bare.addresses
    assert_nil bare.birthday
    assert_empty bare.notes
  end

  # A card that will not read is still a contact: the bytes are what
  # gets served, and no accessor has a repair to offer for a line the
  # parser cannot read. The accessors answer from the lines that read
  # and say nothing about the rest.
  def test_a_card_that_will_not_parse_answers_from_what_read
    assert_empty contact("not a vCard at all").phones
    assert_empty contact("not a vCard at all").properties
    assert_equal "Aiden", contact("FN:Aiden\r\nTEL;HOME:+1-555-1234\r\n").name
  end

  ## Photos

  # The picture the card carries, decoded: PHOTO's base64 payload as
  # bytes, with the mime type read off the decoded bytes themselves —
  # magic bytes cannot mislabel what they are — rather than the TYPE
  # parameter. The synthetic payload carries the JPEG signature the
  # builder gives every image.
  def test_a_photo_reads_decoded_with_a_sniffed_type
    photo = contact(PhotoCard.photo("aiden", bytes: 64)).photo

    assert_equal "image/jpeg", photo.mime_type
    assert_equal PhotoCard.image(64), photo.bytes
  end

  # The sniff's other rows: a picture named PNG or GIF reads as what
  # its bytes are, whatever the TYPE parameter said.
  def test_png_and_gif_payloads_sniff_to_their_types
    png = CARD.sub("FN:Aiden\r\n", photo_property("\x89PNG\r\n\x1A\nx"))
    gif = CARD.sub("FN:Aiden\r\n", photo_property("GIF89ax"))

    assert_equal "image/png", contact(png).photo&.mime_type
    assert_equal "image/gif", contact(gif).photo&.mime_type
  end

  def test_a_card_without_a_photo_has_none
    assert_nil contact.photo

    # The one nil that stays quiet: no PHOTO is no news.
    assert_empty sentry_events
  end

  # A URI-form PHOTO never reaches the sniff: a URI's ":" is not in
  # base64's alphabet and the strict decode refuses the value. Same
  # nil for a payload that is not an image a browser can show — the
  # initials an avatar falls back to, an ordinary absence.
  def test_a_photo_that_is_not_showable_has_none
    uri = CARD.sub("FN:Aiden\r\n", "PHOTO;VALUE=uri:https://example.com/me.jpg\r\n")
    undecodable = CARD.sub("FN:Aiden\r\n", "PHOTO;ENCODING=b:not base64!!\r\n")
    not_an_image = CARD.sub("FN:Aiden\r\n", "PHOTO;ENCODING=b:#{Base64.strict_encode64("text, not an image")}\r\n")

    assert_nil contact(uri).photo
    assert_nil contact(undecodable).photo
    assert_nil contact(not_an_image).photo
  end

  # The departure from the accessor's ordinary nils: a value the
  # strict decoder refuses reports on its way to nil — warning-grade,
  # bad-input level, no card content — so a PHOTO this server cannot
  # read is news rather than initials with no why.
  def test_an_undecodable_photo_reports_the_refusal
    undecodable = CARD.sub("FN:Aiden\r\n", "PHOTO;ENCODING=b:not base64!!\r\n")

    assert_nil contact(undecodable).photo

    assert_equal 1, sentry_events.length
    event = sentry_events.fetch(0)
    assert_equal :warning, event.level
    assert_equal "ArgumentError", event.exception.values.first.type
  end

  # The sniff's nil reports too, a message rather than an exception —
  # there is no error to name, only bytes whose format the signature
  # list does not know, and the message is the record that they
  # arrived.
  def test_a_photo_of_no_known_format_warns
    unknown = CARD.sub("FN:Aiden\r\n", "PHOTO;ENCODING=b:#{Base64.strict_encode64("RIFF____WEBP")}\r\n")

    assert_nil contact(unknown).photo

    assert_equal 1, sentry_messages.length
    assert_match(/PHOTO decoded to no image format/, sentry_messages.fetch(0))
  end

  # The avatar's question, answered from the first bytes: the same
  # yes and no as #photo for a picture and for none, and a yes for a
  # payload broken past its signature, which only the full decode can
  # see. Nothing reports on the way, the photo route's decode being
  # where a broken picture is news.
  def test_photo_asks_only_the_payloads_first_bytes
    broken_tail = CARD.sub("FN:Aiden\r\n", "PHOTO;ENCODING=b:#{Base64.strict_encode64("\xFF\xD8\xFF\xE0" + "x" * 20)}!!\r\n")
    not_an_image = CARD.sub("FN:Aiden\r\n", photo_property("text, not an image"))
    undecodable = CARD.sub("FN:Aiden\r\n", "PHOTO;ENCODING=b:not base64!!\r\n")

    assert_predicate contact(PhotoCard.photo("aiden", bytes: 64)), :photo?
    assert_predicate contact(broken_tail), :photo?
    refute_predicate contact, :photo?
    refute_predicate contact(not_an_image), :photo?
    refute_predicate contact(undecodable), :photo?
    assert_empty sentry_events
  end

  # One PHOTO property carrying a PNG payload, for the sniff's rows.
  def photo_property(payload)
    "PHOTO;ENCODING=b;TYPE=JPEG:#{Base64.strict_encode64(payload)}\r\n"
  end
end
