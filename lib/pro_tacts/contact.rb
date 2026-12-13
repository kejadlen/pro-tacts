require "base64"
require "digest"
require "sentry-ruby"
require "uri"

require "pro_tacts/birthday"
require "pro_tacts/note_sections"
require "pro_tacts/vcard"
require "pro_tacts/vcard/parser"

module ProTacts
  # The readings over card bytes — the readers a card answers about
  # itself no matter who holds it: name, nickname, sort, organization,
  # the phones, emails, and handles a card carries as lines
  # (docs/plans/2026-10-25-contacts-on-entities.md, "The types").
  # Included by Contact and ListedContact, which replaces the
  # one-by-one forwarding; the addresses and the notes, which a group
  # can lend, are read from the holders, not from here.
  #
  # The readings walk the *stored* card — the host's `stored` — which
  # composes nothing. The served card adds only ADR, NOTE, and BDAY
  # lines (#Contact#vcard), so every reading here answers the
  # same over either card, and the listing paths that read nothing but
  # these never pay for a composition.
  module ContactReadings
    # The card the readings walk, the host's own.
    #: () -> VCard
    def stored
      raise NotImplementedError, "a host of ContactReadings holds the stored card"
    end
    # FN's value (RFC 2426 section 3.1.1), in text form.
    #: () -> String?
    def name
      text_of(stored.property("FN"))
    end

    # N's components (RFC 2426 section 3.1.2: family; given; additional;
    # prefixes; suffixes), split and unescaped, or nil with no N at all.
    # Structured data — reading initials off it is the real answer to
    # where a first/last split falls, rather than guessing in the
    # free-text FN.
    #: () -> Array[String?]?
    def name_components
      property = stored.property("N")
      property && components_of(property)
    end

    # NICKNAME's value (RFC 2426 section 3.1.3), in text form — the
    # whole value, as the card spells it, when it comma-lists several.
    #: () -> String?
    def nickname
      text_of(stored.property("NICKNAME"))
    end

    # The name a listing row shows: "Name (Nickname)" when the card
    # carries a NICKNAME — the formal name, the one someone is
    # known by kept beside it — and the plain name otherwise. The
    # card holds the two facts independently, and the detail card shows
    # them apart, the nickname under the name. Nil over a card with
    # no name at all: what it falls back to is the holder's fact, the
    # id where it has one (Identified), as with #sort_key.
    #: () -> String?
    def name_label
      return "#{name} (#{nickname})" if nickname && name

      nickname || name
    end

    # A contact's initials. N's given and family names (RFC 2426
    # section 3.1.2) are structured data and the real answer to "what
    # are this contact's initials" — falling back, when the card
    # carries no N (an organization's own entry, say, with a name but
    # no person to split in two), to one first letter of FN rather
    # than a guess at where a first/last split would fall in free
    # text, and empty over no name at all, the holder's fact as with
    # #sort_key.
    #: () -> String
    def initials
      family, given = name_components || []
      letters = [given, family].filter_map { it[0] if it }
      return letters.join.upcase unless letters.empty?

      name.to_s.strip[0].to_s.upcase
    end

    # The order a contact lists under: N's family name (RFC 2426
    # section 3.1.2), falling back to FN, case-insensitive so the
    # card's spelling of a family name does not move it. What a card
    # with no name at all sorts under is the holder's fact, the id
    # where it has one (Identified).
    #: () -> String
    def sort_key
      family, = name_components || []
      (family || name).to_s.downcase
    end

    # ORG's value (RFC 2426 section 3.5.5), in text form — the whole
    # value as the card spells it, org name and units together, which
    # is what a search reads; no screen has asked for the components
    # apart yet.
    #: () -> String?
    def organization
      text_of(stored.property("ORG"))
    end

    # Whether the card shows as a company rather than a person:
    # Apple's X-ABShowAs:COMPANY, the spelling Contacts.app writes and
    # reads — the phone labels' own precedent for trusting an X-
    # property (docs/plans/2026-09-18-phone-labels.md). Display's fact
    # alone, and a different property from #organization's: a person
    # carries ORG without the flag, and neither is bound to the other.
    #: () -> bool
    def company?
      stored.property("X-ABShowAs")&.text == "COMPANY"
    end

    #: () -> Array[Contact::Phone]
    def phones
      labels = label_lines
      rows("TEL") { |property, line|
        value = text_of(property)
        # RFC 2426 section 3.3.1: `voice` is the type every number has
        # by default, so it names none.
        Contact::Phone.new(
          value:,
          label_line: label_line_of(property, labels),
          types: property.types - %w[voice],
          line:,
          property:,
        ) if value
      }
    end

    #: () -> Array[Contact::Email]
    def emails
      labels = label_lines
      rows("EMAIL") { |property, line|
        value = text_of(property)
        # RFC 2426 section 3.3.2: `internet` is the format every address
        # has by default, so it names none.
        Contact::Email.new(
          value:,
          label_line: label_line_of(property, labels),
          types: property.types - %w[internet],
          line:,
          property:,
        ) if value
      }
    end

    # A line whose value carries no scheme is no URI and no handle
    # this reader can split, and reads as none — the property stays
    # the card's own, shown by Contact#properties.
    #: () -> Array[Contact::Handle]
    def handles
      rows("IMPP") { |property, line|
        scheme, handle = text_of(property)&.split(":", 2)
        next if scheme.nil? || handle.nil? || handle.empty?

        Contact::Handle.new(
          service: property.parameter("X-SERVICE-TYPE"), value: handle, scheme:, line:, property:
        )
      }
    end

    private

    # A property group to the `X-ABLabel` line anchoring it — the
    # label a line's group carries, on a different line than the row it
    # describes. Read off the stored card's own lines: a group lends
    # only bare `ADR` and `NOTE` (db/migrations/004_groups.rb), so
    # every label the served card carries is one the stored card
    # brought (docs/plans/2026-09-18-phone-labels.md, "Reading"). Keyed
    # lowercased, a group name comparing without case as a property
    # name does and as EditedContact#label_of pairs them. A label with
    # no text labels nothing, and is left out.
    #: () -> Hash[String, VCard::Parser::Line]
    def label_lines
      stored.lines
        .filter_map { |line|
          property = line.property
          next if property.nil? || !property.name.casecmp?("X-ABLabel")

          group = property.group
          next if group.nil? || text_of(property).nil?

          [group.downcase, line] #: [String, VCard::Parser::Line]
        }
        .to_h
    end

    #: (VCard::Parser::Property property, Hash[String, VCard::Parser::Line] labels) -> VCard::Parser::Line?
    def label_line_of(property, labels)
      group = property.group
      labels[group.downcase] if group
    end

    # The rows a repeatable property reads as: each line naming it
    # folded by the block, which answers nil for a row with nothing
    # to show.
    #: [T] (String name) { (VCard::Parser::Property, VCard::Parser::Line) -> T? } -> Array[T]
    def rows(name)
      stored.lines.filter_map { |line|
        next unless line.names?(name)

        property = line.property
        yield(property, line) unless property.nil?
      }
    end

    # A text property's value, with the empty one reading as absent:
    # a property whose value carries nothing is one no caller has to
    # tell apart from a property that is not there.
    #: (VCard::Parser::Property? property) -> String?
    def text_of(property)
      return if property.nil?

      value = property.text
      value.empty? ? nil : value
    end

    # A structured value's components, nil in the positions the card
    # left blank: an empty component is as absent as one past the end
    # of the value, and reads the same.
    #: (VCard::Parser::Property property) -> Array[String?]
    def components_of(property)
      property.components.map { it.empty? ? nil : it }
    end
  end

  module ContactReadings
    # The readings of a contact the book holds, with the id the card
    # goes by behind a card with no name at all: the one fallback
    # StoredContact and ListedContact share, so a row and the contact's page
    # name, initial, and order a nameless card alike.
    # @rbs module-self: ContactReadings
    module Identified
      # The id the card goes by, the host's own.
      #: () -> String
      def id
        raise NotImplementedError, "a host of ContactReadings::Identified holds an id"
      end

      #: () -> String
      def name_label = super || id

      #: () -> String
      def initials
        letters = super
        letters.empty? ? id[0].to_s.upcase : letters
      end

      #: () -> String
      def sort_key
        key = super
        key.empty? ? id.downcase : key
      end

      # Not Comparable, for Group#<=>'s reason.
      #: (Identified other) -> Integer?
      def <=>(other)
        [sort_key, id] <=> [other.sort_key, other.id]
      end
    end
  end

  # What a card says, whether or not the book holds it: the stored
  # card, the birthday, and the lines its groups lend it, from which
  # #vcard composes the card a client downloads — the one model of a
  # contact
  # (docs/plans/2026-09-01-contact-is-the-model.md, generalized by
  # docs/plans/2026-10-25-contacts-on-entities.md, "The types").
  #
  # A Contact with no id is a card on its way somewhere rather than a
  # record in the book: an import's preview, a group's lines read back
  # (Group#reading), the index's reading of a card (ListedContact
  # holds one beside the card's id, and answers none of its bytes). A
  # StoredContact is this class with the card's id — the subclass keeps
  # a card the book does not hold out of the screens that link to a
  # contact — and only the store makes one of those.
  #
  # What it holds is the *stored* card — a VCard rather than its bytes,
  # since every caller handing one over already had a card in hand and
  # a class holding bytes would have to make one to answer anything —
  # with the birthday and the lines its groups lend beside it rather
  # than parsed back out of the card they compose into; #vcard composes
  # the served one from the three.
  # Why each sits beside the card instead of in it, and why they are
  # independent rather than two spellings of one fact, is
  # docs/plans/2026-09-05-contact-takes-its-structure.md,
  # docs/plans/2026-08-31-partial-birthdays.md, and
  # docs/plans/2026-08-24-vcard-storage-and-groups.md. An unmodeled
  # BDAY spelling stays the card's own: #properties shows it, and
  # #birthday reads nil over it.
  #
  # The etag hashes the composed card, so it changes exactly when what
  # the client downloads changes, and is derived here and stored
  # nowhere — one constructor, rather than one that computes it and one
  # that takes it on trust. Quoted, the entity-tag's own form (RFC 7232
  # section 2.3), which both the ETag header and getetag carry.
  #
  # The accessors are deliberately shallow, like the parser: a card can
  # carry properties no accessor knows, and CardDAV still serves every
  # one — #properties is the read for those. Their walk is lazy and
  # that is load-bearing rather than style, for the reason the first
  # plan gives under "Contact stops being a Data class": the paths that
  # answer in bytes never ask.
  class Contact
    # @rbs @stored: VCard
    # @rbs @birthday: Birthday?
    # @rbs @inherited: Array[Inherited]
    # @rbs @vcard: VCard
    # @rbs @etag: String
    # @rbs @lent_at: Hash[Integer, Group]
    # @rbs @own: Contact

    include ContactReadings

    # The structured shapes the accessors return: text value and types
    # for TEL (RFC 2426 section 3.3.1) and EMAIL (section 3.3.2), and
    # ADR's seven components (section 3.2.1: post office box, extended
    # address, street, locality, region, postal code, country — nil
    # where the card left the position blank or stopped short of it).
    # A row's `label_line` is the `X-ABLabel` sharing its property
    # group, a different fact from its types
    # (docs/plans/2026-09-18-phone-labels.md, "Reading"), carried as
    # the line so that a save removing the row removes its label with
    # it (docs/plans/2026-10-22-a-row-edits-its-label.md), every
    # shape's `line` is the parsed line it was read from, the address
    # a save names that row by
    # (docs/plans/2026-09-05-web-card-editor.md), a repeatable row's
    # `property` that line's reading, which #rows only builds a row
    # from, so a save splicing it never meets a line that would not
    # read, and an address's `lent_by` the group lending it, nil where
    # the card's own (#lent_at) — a group lends no other row
    # (db/migrations/004_groups.rb).
    # Data classes, whose members the inline syntax cannot read; the
    # signatures live in sig/pro_tacts/contact.rbs.
    # @rbs skip
    Phone = Data.define(:value, :label_line, :types, :line, :property)
    # @rbs skip
    Email = Data.define(:value, :label_line, :types, :line, :property)
    # A handle: an IMPP (RFC 6350 section 6.4.3, from RFC 4770 for
    # 3.0) as Contacts.app spells one, the service its X-SERVICE-TYPE
    # parameter and the value the handle, with the URI scheme it sits
    # under kept apart so a save can write it back — Apple's own
    # `x-apple:` for a service with no scheme, Signal's case
    # (docs/plans/2026-10-18-signal-handles.md).
    # @rbs skip
    Handle = Data.define(:service, :value, :scheme, :line, :property)
    # @rbs skip
    Note = Data.define(:value, :line)
    # @rbs skip
    Photo = Data.define(:mime_type, :bytes)

    # One line a group lends this contact, and the group that lends it,
    # whole (Store#inheritance). Not its name, because two groups may
    # share one, and a screen marking the line opens the one group that
    # lent it (docs/DESIGN.md, "Relationships are navigable"). The
    # position is the group_properties row the line came from, which a
    # member's edit to it writes back to (EditedContact::GroupEdit).
    # @rbs skip
    Inherited = Data.define(:group, :position, :line)
    # @rbs skip
    Address = Data.define(
      :po_box,
      :extended,
      :street,
      :locality,
      :region,
      :postal_code,
      :country,
      :types,
      :label_line,
      :line,
      :property,
      :lent_by,
    )

    # The property name a group's version marker composes under, and
    # every arrival sheds: the marker is composed like the lines it
    # versions and never stored
    # (docs/plans/2026-11-03-a-version-marker-guards-lent-lines.md,
    # "The marker" and "Arrival").
    LENT_MARKER = "X-PT-LENT" #: String

    # An ADR's editable components, in the order the value spells them
    # (RFC 2426 section 3.2.1). The post office box heads that value
    # and is not among them — no screen shows one, and a save
    # preserves its bytes rather than letting a form field near them —
    # so a component's position in the value is one past its index
    # here.
    ADDRESS_COMPONENTS = %w[extended street locality region postal_code country].freeze #: Array[String]

    # The word a row's type column says: the `X-ABLabel` sharing its
    # group, unwrapped from Apple's own vocabulary (`_$!<Other>!$_`
    # reads `Other`), else the types the reader shows, else nil. One
    # word to a reader, whichever of the two spellings the line carries
    # (docs/plans/2026-10-22-a-row-edits-its-label.md, "One word, three
    # spellings"); where a row has both the label wins, which is what
    # Contacts itself shows (docs/plans/2026-09-18-phone-labels.md,
    # "Reading").
    #: (VCard::Parser::Line? label_line, Array[String] types) -> String?
    def self.label_of(label_line, types)
      text = label_line&.property&.text
      return VCard.unwrap(text) unless text.nil? || text.empty?

      types.join(", ") unless types.empty?
    end

    # The words Contacts models as a TYPE value, by the property they
    # type, each to its spelling there: what a client has been seen
    # writing (docs/apple-contacts.md, "The client rewrites every card
    # it touches", and the fixtures), uppercase as Contacts writes
    # them. Any other word is a custom label, the safe direction to be
    # wrong in (docs/plans/2026-10-22-a-row-edits-its-label.md, "The
    # typed kinds' rule"). A word joins when a recorded session shows
    # Contacts spelling it as a type.
    TYPE_WORDS = {
      "TEL" => {"cell" => "CELL", "home" => "HOME", "work" => "WORK"},
      "EMAIL" => {"home" => "HOME", "work" => "WORK"},
      "ADR" => {"home" => "HOME", "work" => "WORK"},
    }.freeze #: Hash[String, Hash[String, String]]

    # Apple's own word for a row of no particular kind, written in its
    # wrapped spelling because that is how the 31 emails labeled Other
    # in the macOS data carry it (docs/plans/2026-09-18-phone-labels.md,
    # "What the data has").
    OTHER = "_$!<Other>!$_" #: String

    # The words the editor offers in a typed row's label field: the
    # type words and Apple's Other.
    #: (String name) -> Array[String]
    def self.typed_words(name) = [*TYPE_WORDS.fetch(name).keys, "other"]

    # A typed row — a phone, an email, an address — rewritten into the
    # card under `value`, its value already in the line's spelling.
    # A label that is nil or says what the row read leaves the header
    # alone, byte for byte; any other takes off what the reader showed
    # and writes the new word (#labeled_lines).
    #: (VCard card, Phone | Email | Address row, String value, String? label) -> VCard
    def self.edited_row(card, row, value, label)
      if label.nil? || label == row.label.to_s.strip
        return card.substitute(row.line.digest, ["#{VCard.header_of(row.property)}#{value}"])
      end

      label_line = row.label_line
      card = card.substitute(label_line.digest, []) if label_line
      card.substitute(row.line.digest, labeled_lines(card, row.property, row.types, value, label))
    end

    # An added typed row's lines into the card, a bare line of `name`
    # under its label.
    #: (VCard card, String name, String value, String? label) -> VCard
    def self.added_row(card, name, value, label)
      property = VCard::Parser::Property.new(group: nil, name:, parameters: [], value: "")
      card.insert(labeled_lines(card, property, [], value, label.to_s))
    end

    # A phone's or an email's edit, one text value: a blank removes
    # the row, a changed one re-escapes from the form, and an unchanged
    # one under a new label keeps its bytes.
    #: (VCard card, Phone | Email row, String? label, Hash[String, String] fields) -> VCard
    def self.edited_value(card, row, label, fields)
      submitted = fields.fetch("value")
      return removed_row(card, row) if submitted.empty?

      edited_row(card, row, submitted == row.value.strip ? row.property.value : VCard.escape(submitted), label)
    end

    # An added phone or email, nothing for a blank one: inserting
    # absence is a no-op (docs/plans/2026-09-05-web-card-editor.md).
    #: (VCard card, String name, String? label, Hash[String, String] fields) -> VCard
    def self.added_value(card, name, label, fields)
      value = fields.fetch("value")
      value.empty? ? card : added_row(card, name, VCard.escape(value), label)
    end

    # A typed row's lines gone from the card: its own, and the
    # `X-ABLabel` sharing its group, which would otherwise be left
    # naming nothing (docs/plans/2026-10-22-a-row-edits-its-label.md,
    # "Removing a row removes its label").
    #: (VCard card, Phone | Email | Address row) -> VCard
    def self.removed_row(card, row)
      card = card.substitute(row.line.digest, [])
      label_line = row.label_line
      label_line ? card.substitute(label_line.digest, []) : card
    end

    # The line of `property` under `value` and the label `label`, and
    # the X-ABLabel beside it where the label needs one. The types the
    # reader showed (`shown`) come off and every other parameter stays
    # — `pref`, the defaults the reader hides — so a relabel removes
    # exactly what the field rendered. A label every comma-separated
    # word of which is a type word goes in as TYPE values; any other
    # goes in an X-ABLabel under the line's group, or the card's
    # lowest free one (VCard#free_group). Blank writes neither.
    #: (VCard card, VCard::Parser::Property property, Array[String] shown, String value, String label) -> Array[String]
    def self.labeled_lines(card, property, shown, value, label)
      kept = property.parameters.reject { |name, type| name.casecmp?("TYPE") && shown.include?(type.downcase) }
      words = label.split(",").map(&:strip).reject(&:empty?)
      none = {} #: Hash[String, String]
      types = TYPE_WORDS.fetch(property.name.upcase, none)
      if words.all? { types.key?(it.downcase) }
        typed = words.map { ["TYPE", types.fetch(it.downcase)] } #: Array[[String, String]]
        line = VCard::Parser::Property.new(group: property.group, name: property.name, parameters: [*kept, *typed], value:)
        return ["#{VCard.header_of(line)}#{value}"]
      end

      group = property.group || card.free_group
      text = label.casecmp?("other") ? OTHER : VCard.escape(label)
      line = VCard::Parser::Property.new(group:, name: property.name, parameters: kept, value:)
      ["#{VCard.header_of(line)}#{value}", "#{group}.X-ABLabel:#{text}"]
    end

    # An address's value, components spliced from the form's fields:
    # the raw components re-joined, or nil when the result is blank
    # throughout (blank is absent, the reader's own rule for an ADR —
    # the caller removes the line). A component that submits its
    # current reading keeps its own bytes — the po box always, having
    # no field, and any other the form left alone — where a moved one
    # re-escapes from the form; the splice over still-escaped
    # components is n_line's own rule (Admin::CardForm),
    # unescape-then-re-escape not being byte-stable. A nil address is
    # an added row: seven fresh positions, po box empty.
    #: (Address? address, Hash[String, String] fields) -> String?
    def self.address_value(address, fields)
      components = address ? VCard.split_raw_components(address.property.value) : [""]
      components << "" while components.length < 7
      ADDRESS_COMPONENTS.each_with_index do |name, index|
        position = index + 1
        value = fields.fetch(name)
        current = address && address.public_send(name).to_s.strip
        components[position] = value == current ? components.fetch(position) : VCard.escape(value)
      end
      components.join(";") unless components.all?(&:empty?)
    end

    private_class_method :labeled_lines

    # Reopened rather than defined in the blocks above, for the reason
    # VCard::Parser::Property is. Each row answers the editor the same
    # three things — its label, its fields by form name, and itself
    # rewritten into a card — and each class writes an added one, so
    # the save walks every kind alike and the difference between
    # them is where each writes its label
    # (docs/plans/2026-10-22-a-row-edits-its-label.md, "The row writes
    # its own label").
    class Phone
      #: () -> Array[String]
      def self.label_words = Contact.typed_words("TEL")

      #: () -> Array[String]
      def self.field_names = %w[value]

      #: () -> String?
      def label = Contact.label_of(label_line, types)

      #: () -> Hash[String, String]
      def fields = {"value" => value}

      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def edit(card, label, fields)
        Contact.edited_value(card, self, label, fields)
      end

      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def self.add(card, label, fields)
        Contact.added_value(card, "TEL", label, fields)
      end
    end

    class Email
      #: () -> Array[String]
      def self.label_words = Contact.typed_words("EMAIL")

      #: () -> Array[String]
      def self.field_names = %w[value]

      #: () -> String?
      def label = Contact.label_of(label_line, types)

      #: () -> Hash[String, String]
      def fields = {"value" => value}

      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def edit(card, label, fields)
        Contact.edited_value(card, self, label, fields)
      end

      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def self.add(card, label, fields)
        Contact.added_value(card, "EMAIL", label, fields)
      end
    end

    class Address
      #: () -> Array[String]
      def self.label_words = Contact.typed_words("ADR")

      # The components as the screens show them — street, then
      # everything after it — the shape the design's own address rows
      # settled on, and one shape for a contact's card and a group's
      # alike. Not `lines`: an address's `line` is the vCard line it
      # was read from.
      #: () -> Array[String]
      def display_lines
        [
          [street, extended].compact.join(" "),
          [locality, region, postal_code].compact.join(", "),
          country,
        ].compact.reject { it.empty? }
      end

      # Where an address row opens: Apple Maps, searched for the lines
      # the row shows. The book syncs to Apple's clients, so on a phone
      # or a Mac the link hands off to the Maps app, and anywhere else
      # maps.apple.com is a web map — one URL rather than a guess at
      # the device. The query is the displayed lines rather than the
      # raw components, so the place searched is the place read; the
      # post office box, which no screen shows, finds nothing on a map
      # anyway.
      #: () -> String
      def map_url
        "https://maps.apple.com/?" + URI.encode_www_form(address: display_lines.join(", "))
      end

      #: () -> Array[String]
      def self.field_names = ADDRESS_COMPONENTS

      #: () -> String?
      def label = Contact.label_of(label_line, types)

      #: () -> Hash[String, String]
      def fields
        ADDRESS_COMPONENTS.to_h {
          field = [it, public_send(it).to_s] #: [String, String]
          field
        }
      end

      # Removal is the reader's own rule (Contact#address_of): a
      # row blank throughout, po box included, removes the line, where a
      # partially blanked one keeps it — partial blanks are legal empty
      # components.
      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def edit(card, label, fields)
        value = Contact.address_value(self, fields)
        value ? Contact.edited_row(card, self, value, label) : Contact.removed_row(card, self)
      end

      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def self.add(card, label, fields)
        value = Contact.address_value(nil, fields)
        value ? Contact.added_row(card, "ADR", value, label) : card
      end
    end

    class Handle
      # Signal, the one service this server writes
      # (docs/plans/2026-10-18-signal-handles.md); any other is typed.
      #: () -> Array[String]
      def self.label_words = %w[signal]

      #: () -> Array[String]
      def self.field_names = %w[value]

      # A handle's word is its service, the column the record card has
      # always shown it in.
      #: () -> String?
      def label = service

      #: () -> Hash[String, String]
      def fields = {"value" => value}

      # A blank handle removes the line, a service alone being nothing
      # to reach anyone at. A changed handle under an unchanged service
      # swaps under the line's own header and scheme, the phones' rule;
      # a changed service rewrites the header around the line's other
      # parameters and moves the handle under `x-apple:`, the line's old
      # scheme naming the old service's protocol
      # (docs/plans/2026-10-18-signal-handles.md, "The service is the
      # row's").
      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def edit(card, label, fields)
        submitted = fields.fetch("value")
        return card.substitute(line.digest, []) if submitted.empty?

        written =
          if label.nil? || label == service.to_s.strip
            "#{VCard.header_of(property)}#{scheme}:#{VCard.escape(submitted)}"
          else
            Contact.handle_line(label, submitted, property)
          end
        card.substitute(line.digest, [written])
      end

      #: (VCard card, String? label, Hash[String, String] fields) -> VCard
      def self.add(card, label, fields)
        value = fields.fetch("value")
        value.empty? ? card : card.insert([Contact.handle_line(label.to_s, value)])
      end
    end

    # A handle's line in Contacts.app's spelling, the service in
    # X-SERVICE-TYPE and the handle under `x-apple:`
    # (docs/plans/2026-10-18-signal-handles.md), keeping the group and
    # the other parameters of the line it replaces, if any. A blank
    # service names none. The characters a parameter value cannot
    # carry, quoted or not (RFC 2425 section 5.8.2's QSAFE-CHAR), are
    # dropped; VCard.header_of quotes what needs it.
    #: (String service, String value, ?VCard::Parser::Property? replaced) -> String
    def self.handle_line(service, value, replaced = nil)
      service = service.gsub(/[\x00-\x1F\x7F"]/, "")
      kept = (replaced&.parameters || []).reject { |name, _| name.casecmp?("X-SERVICE-TYPE") }
      parameters = service.empty? ? kept : [*kept, ["X-SERVICE-TYPE", service]] #: Array[[String, String]]
      property = VCard::Parser::Property.new(group: replaced&.group, name: "IMPP", parameters:, value: "")
      "#{VCard.header_of(property)}x-apple:#{VCard.escape(value)}"
    end

    # The version of the lines one group lends: a SHA-256 over each
    # line as the group stores it, in lending order, then the group's
    # label, which heads the note section a client reads back. A group
    # lends bare lines (db/migrations/004_groups.rb) that compose byte
    # for byte into every member's card, so the stored lines are the
    # state every member was sent. NUL, which no card text can carry
    # (VCard.text?), separates them unambiguously. Stored nowhere, the
    # etag's own posture; it moves when a line or the label moves and
    # nothing else
    # (docs/plans/2026-11-03-a-version-marker-guards-lent-lines.md,
    # "The marker").
    #: (Group group, Array[String] lines) -> String
    def self.lent_version(group, lines)
      Digest::SHA256.hexdigest([*lines, group.label].join("\0"))
    end

    #: (VCard vcard) -> String
    def self.etag_for(vcard)
      %("#{Digest::SHA256.hexdigest(vcard.to_s)}")
    end

    # A contact from a stored card, its birthday, and the content
    # lines it inherits from its groups. Why `birthday:` and
    # `inherited:` are required and carry no default, and why the card
    # is `stored:` rather than `vcard:`, is
    # docs/plans/2026-09-05-contact-takes-its-structure.md, "The
    # contracts".
    #: (stored: VCard, birthday: Birthday?, inherited: Array[Inherited]) -> void
    def initialize(stored:, birthday:, inherited:)
      @stored = stored
      @birthday = birthday
      @inherited = inherited
    end

    # The stored card, without the birthday composed in — the editor's
    # handle on the bytes it mutates (docs/plans/2026-09-05-web-card-editor.md).
    # The readings answer from it; what a client downloads is #vcard,
    # composed, and the stored one is what a surgical edit applies to,
    # and what the store writes back after it.
    attr_reader :stored

    # The model held beside the card (see the class comment) — the
    # store's fact, not a parse of the served one. Nil over a card
    # carrying an unmodeled BDAY spelling; showing that is
    # #properties' job.
    attr_reader :birthday

    # The lines this contact's groups lend it (Inherited), which a
    # submitted card is measured against to tell a member's edit to a
    # shared line from a line of its own (EditedContact).
    attr_reader :inherited

    # Each lending group and the version of the lines it lends this
    # contact (Contact.lent_version), in the order the
    # inheritance first names them.
    #: () -> Array[[Group, String]]
    def lent_versions
      @inherited.group_by { it.group.id }.values.map { |rows|
        group = rows.fetch(0).group
        [group, Contact.lent_version(group, rows.map(&:line))] #: [Group, String]
      }
    end

    # The marker lines composition writes, one per lending group: the
    # marker name, the group's label, and the version of its lines.
    # The label rather than the id names the group — it is the word
    # the card already carries, the note section's header, unique like
    # a name (db/migrations/008_group_names.rb) and stable across a
    # seed, where a minted id is not — and the value splits back on its
    # last colon, a label being a person's words and the version hex.
    # Escaped as a text value, so a label's comma or semicolon reads
    # back as the label (EditedContact#take_markers).
    #: () -> Array[String]
    def lent_markers
      lent_versions.map { |group, version| "#{LENT_MARKER}:#{VCard.escape("#{group.label}:#{version}")}" }
    end

    # The card to serve: the stored one with the inherited lines, the
    # birthday, and one version marker per lending group composed back
    # in, in that order, each immediately before END:VCARD — stored +
    # inherited + birthday, the card a client downloads. A lent NOTE is
    # the one exception: it composes as a labeled section inside the
    # member's single NOTE, not as a second line
    # (docs/plans/2026-09-25-one-note-per-contact.md). The marker names
    # the version of the group's lines the card was composed from, and
    # a submission's deletions and edits of those lines are decided
    # against it
    # (docs/plans/2026-11-03-a-version-marker-guards-lent-lines.md).
    # A birthday
    # with no wire form, or none at all, and an empty inheritance leave
    # their halves as they lie, and an empty inheritance is #insert's
    # own no-op — the same card object — so a contact in no group serves
    # exactly its stored bytes, etag included. Composed on first ask and
    # memoized, and the etag's derivation deferred with it: a caller
    # that reads neither — and the listing paths read neither — pays for
    # no composition of its own.
    #: () -> VCard
    def vcard
      return @vcard if defined?(@vcard)

      lent_notes, lent_lines = @inherited.partition { |row| note_row?(row.line) }
      with_inherited = @stored.insert(lent_lines.map { it.line })
      composed = composed_note(lent_notes)
      with_note = composed ? with_inherited.replace("NOTE", [composed]) : with_inherited
      line = @birthday&.to_line
      inserted = lent_markers
      inserted.unshift(line) if line
      @vcard = with_note.insert(inserted)
    end

    # The same contact with nothing its groups lend it: the editor's
    # subject, because a form rendered from the composed contact would
    # save a group's value into the member's own card — the
    # materialization the composition exists to avoid
    # (docs/plans/2026-08-24-vcard-storage-and-groups.md). The etag is
    # not this one's: a screen guarding a save still carries the
    # composed one, which is what a client downloads and what the
    # store's change log records.
    #: () -> Contact
    def own
      return @own if defined?(@own)

      @own = Contact.new(stored: @stored, birthday: @birthday, inherited: [])
    end

    # The same contact over another card and birthday, still lent what
    # its groups lend it: what an import proposes this contact become
    # (Import::Merge), composed the way the stored one is so that the
    # editor rendered over it carries the etag its save will recompute.
    # A proposal with no id: StoredContact keeps its id, and only the
    # store makes one of those.
    #: (stored: VCard, birthday: Birthday?) -> Contact
    def with(stored:, birthday:)
      Contact.new(stored:, birthday:, inherited: @inherited)
    end

    #: () -> String
    def etag
      return @etag if defined?(@etag)

      @etag = Contact.etag_for(vcard)
    end

    # What a console session sees for one (console.rb): the default
    # would carry the stored card's whole bytes through @stored, which
    # makes a listing of contacts unreadable at a prompt. #name parses
    # the card; no app path inspects a contact, so the parse is a
    # session's price alone.
    #: () -> String
    def inspect
      parts = [] #: Array[String]
      parts << "name=#{name.inspect}" if name
      "#<#{self.class.name} #{parts.join(" ")}>"
    end

    # The image formats a decoded PHOTO is recognized by, prefix to
    # mime type. A picture's type is read off the decoded bytes rather
    # than the TYPE parameter because magic bytes cannot mislabel what
    # they are and no allowlist of client spellings has to be kept;
    # binary literals, because the decoded payload is.
    PHOTO_SIGNATURES = [
      ["\xFF\xD8\xFF".b, "image/jpeg"],
      ["\x89PNG\r\n\x1A\n".b, "image/png"],
      ["GIF87a".b, "image/gif"],
      ["GIF89a".b, "image/gif"],
    ].freeze #: Array[[String, String]]

    # The picture the card carries, when it carries one a browser can
    # show: PHOTO's value base64-decoded and named by its own magic
    # bytes. The inline spelling is the one macOS sends; a URI-form
    # PHOTO never reaches the sniff, because a URI's ":" is not in
    # base64's alphabet and the strict decode refuses it. Nil for no
    # PHOTO, an undecodable one, or one that sniffs to no known format
    # — the initials an avatar falls back to, an ordinary absence
    # rather than an error, exactly like the other accessors' nils.
    # The two failures among those nils report on the way there —
    # warning-grade, carrying no card content — because a PHOTO this
    # server cannot read is news either way it fails: a decode
    # refusal could be the URI form, legal vCard (RFC 2426 section
    # 3.1.4) that no client here sends yet, and a decode that sniffs
    # to nothing is either junk that happened to decode or an image
    # format the signature list does not cover yet. At the read
    # rather than the arrival, unlike the parser's
    # reports (Web#report_broken_assumptions): no arrival probe reads
    # PHOTO, and a stored card can predate the report, while the
    # decode runs only where an avatar renders and Sentry groups the
    # repeats into one issue.
    #: () -> Photo?
    def photo
      property = stored.property("PHOTO")
      return if property.nil?

      begin
        bytes = Base64.strict_decode64(property.value)
      rescue ArgumentError => error
        Sentry.capture_exception(error, level: :warning)
        return
      end

      picture = Contact.photo_of(bytes)
      if picture.nil?
        Sentry.capture_message(
          "a card's PHOTO decoded to no image format this server recognizes",
          level: :warning,
        )
      end
      picture
    end

    # Whether the card carries a picture an avatar should ask the photo
    # route for: #photo's answer read off the first bytes alone
    # (Contact.photo_head?).
    #: () -> bool
    def photo?
      value = stored.property("PHOTO")&.value
      !value.nil? && Contact.photo_head?(value)
    end

    # Base64 characters enough to decode past the longest signature:
    # twelve bytes, four characters to every three.
    PHOTO_HEAD = 16 #: Integer

    # Whether a PHOTO value's first characters decode to an image's
    # magic bytes, the only bytes the sniff looks at. The rest of the
    # payload is not decoded, so a PHOTO broken past them renders as an
    # image the photo route then refuses: the price of not decoding
    # every picture on a page to draw a list of them. A value cut to
    # PHOTO_HEAD reads the same, which is what lets the index hand over
    # no more of one (Store#listed_contacts).
    #: (String value) -> bool
    def self.photo_head?(value)
      head = Base64.strict_decode64(value[0, PHOTO_HEAD].to_s)
      PHOTO_SIGNATURES.any? { head.start_with?(it.first) }
    rescue ArgumentError
      false
    end

    # Bytes as a picture a browser can show, named by its magic
    # bytes (PHOTO_SIGNATURES), or nil for a format the list does not
    # cover. A card's PHOTO and a group's upload are judged alike.
    #: (String bytes) -> Photo?
    def self.photo_of(bytes)
      signature = PHOTO_SIGNATURES.find { bytes.start_with?(it.first) }
      Photo.new(mime_type: signature.fetch(1), bytes:) if signature
    end

    # The substrate the typed accessors sit on, and the read for what
    # none of them models. The version marker is not among them: it is
    # the server's own punctuation, not a fact about the contact, and
    # no screen or import must read it as one.
    #: () -> Array[VCard::Parser::Property]
    def properties = vcard.properties.reject { it.name.casecmp?(LENT_MARKER) == true }

    # The birthday, for display: the model's, including the shapes no
    # client is sent, then a BDAY still in the card — read the way a
    # write reads one, else shown raw. The prose is Birthday#to_s.
    #: () -> String?
    def birthday_label
      return birthday.to_s if birthday

      property = properties.find { it.name.casecmp?("BDAY") }
      return nil if property.nil?

      Birthday.from_property(property)&.to_s || property.value
    end

    # The served card's addresses, the member's own and what its
    # groups lend alike, each told the group lending it (#lent_at).
    #: () -> Array[Address]
    def addresses
      labels = label_lines
      served_rows("ADR") { |property, line, lent_by|
        address_of(property, label_line: label_line_of(property, labels), line:, lent_by:)
      }
    end

    # The card's NOTEs (RFC 2426 section 3.6.2), in text form. On the
    # stored card this is at most one — the one-note invariant
    # (docs/plans/2026-09-25-one-note-per-contact.md) — and on the
    # composed card it is exactly one wherever a group lends a note,
    # the member's own and every lent one joined into a single value
    # that #vcard builds. The reader stays a plural because the
    # composed card is bytes like any other: a card a client sent
    # before the invariant, or one this server did not compose, says
    # whatever its lines say.
    #: () -> Array[Note]
    def notes
      served_rows("NOTE") { |property, line|
        value = text_of(property)
        Note.new(value:, line:) if value
      }
    end

    private

    # Which of the composed card's lines the groups lend, keyed by where
    # each sits in #vcard's parse: #vcard appends what the groups lend
    # after the stored card's own lines, so a walk that spends the
    # stored card's copies first leaves every lent line to pair with the
    # inherited row composition placed there. A member whose own card
    # spells a line exactly as its group lends — an address already on
    # the card when its holder joined — reads as the member's own first
    # and the group's second; a match on bytes would name the group over
    # both copies. Keyed by position rather than by the Line itself
    # because a Line is a value: the two copies a card holds of one line
    # hash alike, and only where each sits tells them apart. A NOTE is
    # never matched: a lent one composes as a section of the member's
    # single NOTE, so a screen marking one reads the inheritance
    # directly.
    #: () -> Hash[Integer, Group]
    def lent_at
      return @lent_at if defined?(@lent_at)

      rows = @inherited.reject { note_row?(it.line) } #: Array[Inherited]
      # Nothing lent outside a note is nothing to place, and the walk
      # below copies every line of both cards to find that out.
      return @lent_at = {} if rows.empty?

      remaining = @stored.lines.map { it.verbatim.chomp }.tally
      @lent_at = {} #: Hash[Integer, Group]
      vcard.lines.each_with_index do |served, index|
        next if served.names?("NOTE")

        bytes = served.verbatim.chomp
        count = remaining[bytes] || 0
        if count.positive?
          remaining[bytes] = count - 1
        elsif (row = rows.shift)
          @lent_at[index] = row.group
        end
      end
      @lent_at
    end

    # A lent line's text. Every write that stores one reads it first
    # (#composed_note's reason), so one that will not read raises
    # rather than being skipped as though the group lent nothing.
    #: (Inherited row) -> String
    def self.lent_text(row)
      property = VCard.new(row.line).lines.fetch(0).property
      raise "group #{row.group.id} lends a line that will not read" if property.nil?

      property.text
    end

    # Whether a lent line is a NOTE, read off its bytes the way
    # EditedContact reads a property name off them: the group schema
    # admits no `item1.` prefix to strip (db/migrations/004_groups.rb).
    #: (String line) -> bool
    def note_row?(line)
      line[/\A[^;:]*/].to_s.casecmp?("NOTE") == true
    end

    # The one NOTE the served card carries, as a content line: the
    # member's own text and the lent notes as sections, written
    # through NoteSections and escaped the way the editors write a
    # text value, with no terminator so it takes the one of the line it
    # replaces and an LF card stays one (VCard#replace). Nil where nothing is lent — a member whose groups
    # hold no note serves its own NOTE's bytes as they lie, whatever
    # they say, the editor's whole safety.
    #
    # A member holds at most one NOTE: migration 012 joined the
    # stored ones and Store#assert_one_note refuses a write of two. A
    # lent line that will not read is a broken assumption too, every
    # write the schema and EditedContact#shareable? gate reading it
    # first, so it raises (Contact.lent_text).
    #: (Array[Inherited] rows) -> String?
    def composed_note(rows)
      return if rows.empty?

      sections = rows.map { NoteSections::Section.new(label: it.group.label, text: Contact.lent_text(it)) }
      member = @stored.property("NOTE")&.text.to_s
      "NOTE:#{VCard.escape(NoteSections.join(member, sections))}"
    end

    # ContactReadings#rows over the served card rather than the stored
    # one, each row told which group lends its line — the provenance a
    # screen marks a row with, carried by position rather than read
    # back off the bytes (#lent_at's reason).
    #: [T] (String name) { (VCard::Parser::Property, VCard::Parser::Line, Group?) -> T? } -> Array[T]
    def served_rows(name)
      vcard.lines.each.with_index.filter_map { |line, index|
        next unless line.names?(name)

        property = line.property
        yield(property, line, lent_at[index]) unless property.nil?
      }
    end

    # ADR's components, with a value that is blank throughout reading
    # as no address at all. Carries the line it was read from and its
    # reading, the other provenance-carrying shapes' own address for a
    # save.
    #: (VCard::Parser::Property property, label_line: VCard::Parser::Line?, line: VCard::Parser::Line, lent_by: Group?) -> Address?
    def address_of(property, label_line:, line:, lent_by:)
      components = components_of(property)
      return if components.none?

      po_box, extended, street, locality, region, postal_code, country = components
      Address.new(po_box:, extended:, street:, locality:, region:, postal_code:, country:, types: property.types, label_line:, line:,
                  property:, lent_by:)
    end
  end
end
