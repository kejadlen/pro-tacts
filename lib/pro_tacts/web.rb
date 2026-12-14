
require "pathname"

require "pro_tacts"
require "sentry-ruby"

require "rack/deflater"
require "rack/rewindable_input"
require "roda"

require "pro_tacts/stored_contact"
require "pro_tacts/exchange_log"
require "pro_tacts/refusal_alerts"
require "pro_tacts/store"
require "pro_tacts/proxy_auth"
require "pro_tacts/tracing"
require "roda/plugins/dav_verbs"

module ProTacts
  class Web < Roda
    # @rbs @contacts: Array[StoredContact]?
    # @rbs @ctag: String?
    # @rbs @login: String
    # @rbs @book: Set[String]?

    # The vendored Gloss CSS and the admin app's own stylesheet (see
    # docs/DESIGN.md); relative to this file rather than $0 for the same
    # reason Store::MIGRATIONS is, and served by Roda's own `public`
    # plugin rather than by the proxy in front, which passes every
    # request through and writes the login on it (ProxyAuth).
    PUBLIC_ROOT = Pathname.new(
      __dir__ #: String
    ).parent.parent / "public" #: Pathname

    # The store this app serves from. config.ru builds it and hands it in;
    # nothing here reaches for a global to find one, which is what lets a
    # test point the app at a throwaway database. Kept in Roda's own opts
    # rather than a class variable, so it is frozen with the app and a
    # write after that raises instead of quietly taking effect.
    #: (Store store) -> void
    def self.store=(store)
      opts[:store] = store
    end

    #: () -> Store
    def self.store
      opts.fetch(:store) do
        raise "no store: hand one to ProTacts::Web.store= before serving"
      end
    end

    # The pages and the files they load, gzipped for a browser that
    # asks: /contacts is half a megabyte of markup that compresses
    # thirtyfold, and a phone on the tailnet pays for every byte. Only
    # those types, so a DAV response — XML or a card — goes out as the
    # bytes the clients were confirmed against (docs/carddav.md), and a
    # picture, compressed already, is not squeezed again. Outermost,
    # so the exchange log below records a body as the app wrote it.
    use Rack::Deflater, include: %w[text/html text/css text/javascript]

    # RewindableInput lets the exchange log below read the request body
    # after the application has.
    use Rack::RewindableInput::Middleware
    use Sentry::Rack::CaptureExceptions

    # Inside CaptureExceptions, so the exchange tag lands on the scope it
    # opens for the request. Outside the route's identity gate
    # (the error handler below), and safe there because a 401 is not a failure it
    # keeps (ExchangeLog#failed?). The log opens when Roda builds the
    # stack, not here, so requiring the app writes nothing.
    use ProTacts::ExchangeLog, path: ProTacts.config.exchange_log_path, everything: ProTacts.config.debug?

    # Inside ExchangeLog, which marks the DAV exchanges this alerts on
    # and has already tagged the scope the warning is sent from.
    use ProTacts::RefusalAlerts

    plugin :all_verbs
    plugin :dav_verbs
    plugin :public, root: PUBLIC_ROOT.to_s
    plugin :caching
    plugin :hash_branches

    # A DAV 404 warns through RefusalAlerts; an admin one reports nothing.
    plugin :not_found do
      "Not Found"
    end

    # The login is ambient — the proxy writes it for whichever tailnet
    # device is asking — so no cookie is involved and SameSite holds
    # nothing back: a page on another site could submit a form here and
    # the app would apply it as whoever's device opened it. A write the
    # browser marks as anything but same-origin gets an empty 403. One
    # carrying no Sec-Fetch-Site at all passes, because that is every
    # DAV client and curl, and no page a current browser sends.
    plugin :sec_fetch_site_csrf, allow_missing: true, csrf_failure: :empty_403

    # The shape checks a form's own fields are held to (#card_form_params),
    # raising TypecastParams::Error for a POST no page here sends, which
    # the error handler below answers as a 400. A walk row's path
    # (`/import/:upload/:index`) is the groups dialog's `land`, read
    # back into its parts: the redirect is not a form field's to
    # choose, so any other shape — which no page here renders — is
    # refused rather than followed.
    plugin :typecast_params do
      handle_type(:walk_row) do |v|
        row = (v if v.is_a?(String))&.match(%r{\A/import/([a-z]+)/(\d+)\z})
        raise Roda::RodaPlugins::TypecastParams::Error, "not a walk row: #{v.inspect}" if row.nil?

        # Kernel's, the block running as a TypecastParams instance
        # whose own #Integer reads a param by that name.
        [row[1].to_s, ::Kernel::Integer(row[2], 10)]
      end
    end

    # The two refusals raised as exceptions and mapped to a response.
    # ProxyAuth.login raises MissingLogin for a request that names
    # nobody, and this answers it with the 401; typecast_params raises
    # its Error for a form field in a shape no page here posts, and
    # this answers it with the 400. `classes:` keeps the plugin from
    # touching any other raise — an unexpected failure still
    # propagates to Sentry::Rack::CaptureExceptions outside the app,
    # where it is reported, so this handler must not widen.
    #
    # A 401 must carry a challenge (RFC 9110 section 15.5.2), and
    # `Proxy-Identity` is no registered scheme: it tells the client
    # that the credential is the login its proxy vouches for, which
    # nothing the client could send supplies.
    #
    # The body names the header that was read, because the failure it
    # reports is almost always a proxy writing some other one. Naming
    # it hands an attacker nothing: the proxy overwrites the header on
    # every request, so knowing which one it is buys no way to forge
    # it.
    plugin :error_handler, classes: [ProxyAuth::MissingLogin, Roda::RodaPlugins::TypecastParams::Error] do |e|
      response["Content-Type"] = "text/plain"
      case e
      when ProxyAuth::MissingLogin
        response.status = 401
        response["WWW-Authenticate"] = "Proxy-Identity"
        "Unauthorized: no login on the #{ProxyAuth::HEADER} header.\n" \
        "The proxy in front of this app writes that header.\n"
      else
        response.status = 400
        "Bad Request: #{e.param_name} is not the shape this app's forms send.\n"
      end
    end

    # The router's trunk: the identity gate, the static files, and the
    # root the admin and DAV halves share. Every other first segment is
    # a hash_branch in lib/pro_tacts/web/, run on this same instance, so
    # what the trunk sets they see.
    route do |r|
      # Every request names a tailnet user or is refused — the static
      # files included — because #login raises for one that names
      # nobody and the error handler above answers it.
      @login = ProxyAuth.login(r.env)

      # A write another site's page sent, refused before any route can
      # apply it (the plugin's comment above).
      check_sec_fetch_site!

      r.public
      r.hash_branches

      r.is "" do
        # The dashboard home: the one human-facing screen's home
        # (docs/DESIGN.md), a GET alongside the PROPFIND below it —
        # same path, disjoint verbs, and a browser's plain GET is no
        # DAV client's bootstrap. The create dialog rides along hidden
        # in the render (see Admin::ContactDialog).
        r.get do
          dashboard
        end

        r.propfind do
          current_user_principal("/")
        end
      end
    end

    private

    #: () -> Store
    def store
      self.class.store
    end

    # The params Admin::CardForm reads, held to the shapes the contact
    # and group editors post: each text field a string, every
    # repeatable row — standing, keyed by its digest or its position,
    # or added, by its add index — a hash of its label and its kind's
    # field strings (CardForm::ROWS), the address rows — components,
    # not card lines — a hash of their label and component strings
    # (Contact::ADDRESS_COMPONENTS), and the birthday row a hash of
    # component strings.
    # Any other shape is a POST made by hand, refused here as a 400
    # (the error handler) rather than read around in CardForm. An
    # absent field is a form that rendered no such rows — or a name
    # input a company disables — and passes.
    #: () -> Hash[String, untyped]
    def card_form_params
      typecast_params.str(%w[first middle last organization nickname note])
      Admin::CardForm::ROWS.each do |field, kind|
        fields = ["label", *kind.field_names]
        [field, "new_#{field}"].each do |key|
          rows = typecast_params.Hash(key)
          rows&.each_key { typecast_params[key][it].str(fields) }
        end
      end
      ["address", "new_address"].each do |key|
        rows = typecast_params.Hash(key)
        rows&.each_key { typecast_params[key][it].str(["label", *Contact::ADDRESS_COMPONENTS]) }
      end
      typecast_params["birthday"].str(%w[year month day]) if typecast_params.Hash("birthday")
      request.params
    end

    # A form's list of ids: none for a field absent — no box ticked —
    # and a 400 for one that is not a list of strings.
    #: (String key) -> Array[String]
    def ids_in(key)
      typecast_params.array(:str, key) || []
    end

    # The file part the form sent: none for a POST carrying no file,
    # and a 400 for a field that is not one.
    #: (String key) -> Hash[Symbol, untyped]?
    def file_in(key)
      typecast_params.file(key)
    end

    # One step of a request, timed as a span inside its request's span
    # so a slow screen names its slow step. The name is the step's whole
    # name; a span carries counts and never a value a person typed or a
    # card holds, since its attributes reach Sentry whatever
    # send_default_pii says.
    #: [T] (String name) { (OpenTelemetry::Trace::Span) -> T } -> T
    def span(name, &)
      Tracing::TRACER.in_span(name) { |step, _context| yield step }
    end
  end
end

# The branches reopen Web, so they load once the plugins they call are in.
require "pro_tacts/web/api"
require "pro_tacts/web/contacts"
require "pro_tacts/web/dav"
require "pro_tacts/web/groups"
require "pro_tacts/web/import"
require "pro_tacts/web/search"
require "pro_tacts/web/setup"
