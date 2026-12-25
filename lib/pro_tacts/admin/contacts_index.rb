require "pro_tacts/admin/phlex"

require "pro_tacts/admin/contact_row"
require "pro_tacts/admin/layout"

module ProTacts
  module Admin
    # GET /contacts — every contact in one list, sorted by last name:
    # the one screen that browses the whole contact set (docs/DESIGN.md,
    # "The core idea"), in ListedContact#<=>'s order. Rows carry the
    # label the dashboard's rows do (Contact#name_label) and the
    # contact's groups as chips under it.
    #
    # Nothing on the page narrows the list. Finding a contact is the
    # header's search, which matches every field rather than the name
    # alone; a filter here would be a second, weaker match that could
    # only disagree with it. This page is for reading the book by letter.
    class ContactsIndex < Phlex::HTML
      # @rbs @rows: Array[ListedContact]
      # @rbs @login: String
      # @rbs @groups_of: Hash[String, Array[ListedGroup]]

      #: (contacts: Array[ListedContact], groups: Array[ListedGroup], login: String) -> void
      def initialize(contacts:, groups:, login:)
        @login = login
        @rows = contacts.sort
        # Whole groups inverted into memberships, the way Admin::Search
        # inverts them: which groups a contact is in is the store's
        # fact, read from that side once instead of per row. The
        # inversion keeps Store#all_groups' order.
        @groups_of = {}
        groups.each { |group| group.members.each { (@groups_of[it] ||= []) << group } }
      end

      def view_template
        render Layout.new(title: "Contacts", login: @login) do
          section(class: "contacts-list") do
            div(class: "section-head") do
              h2(class: "type-label") { "contacts (#{@rows.length})" }
            end
            if @rows.empty?
              p(class: "type-body-sm") { "No contacts yet." }
            else
              div(class: "letter-groups") do
                letter_groups.each do |letter, rows|
                  section do
                    h3(class: "type-label") { letter }
                    ul(class: "card") do
                      rows.each { render ContactRow.new(contact: it, groups: @groups_of.fetch(it.id, [])) }
                    end
                  end
                end
              end
            end
          end
        end
      end

      private

      # The rows cut at each first letter of ListedContact#sort_key, the way
      # a phone's contacts list is: a contact files under the letter
      # it sorts by, so one with no family name files under its FN's.
      # An accent files with its base letter, whose rows it follows,
      # and anything that is no letter at all files under "#", after
      # Z. The rows arrive sorted, and group_by keeps their order
      # within each letter.
      #: () -> Array[[String, Array[ListedContact]]]
      def letter_groups
        @rows
          .group_by { letter_of(it) }
          .sort_by { |letter, _| [letter == "#" ? 1 : 0, letter] }
      end

      #: (ListedContact contact) -> String
      def letter_of(contact)
        base = contact.sort_key.unicode_normalize(:nfd)[0].to_s
        base.match?(/[a-z]/) ? base.upcase : "#"
      end
    end
  end
end
