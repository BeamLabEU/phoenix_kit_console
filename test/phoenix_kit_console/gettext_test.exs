defmodule PhoenixKitConsole.GettextTest do
  @moduledoc """
  The module's own catalogue (`priv/gettext`: `default.pot`, `en`, `et`, `ru`) ships with
  the package and covers every string, the labels declared as data included. Modelled on
  `phoenix_kit_hello_world`'s tests of the same things.

  After adding or changing a string: `mix gettext.extract --merge`, fill the new `msgstr`
  in `et` and `ru` (`en` stays empty) and clear every `#, fuzzy` the merge produced.
  """
  use ExUnit.Case, async: false

  alias PhoenixKit.Dashboard.Tab

  @backend PhoenixKitConsole.Gettext

  setup do
    locale = Gettext.get_locale(@backend)
    on_exit(fn -> Gettext.put_locale(@backend, locale) end)
  end

  test "every tab and the permission entry name this module's backend" do
    for tab <- PhoenixKitConsole.admin_tabs() do
      assert tab.gettext_backend == @backend, "#{tab.id} has no backend"
      assert tab.gettext_domain == "default"
    end

    meta = PhoenixKitConsole.permission_metadata()
    assert meta.gettext_backend == @backend
    assert meta.gettext_domain == "default"
  end

  test "every label declared as data is pinned for the extractor" do
    types =
      for type <- PhoenixKitConsole.notification_types(),
          entry <- [type | type.sub_types],
          field <- [:label, :description, :example],
          text = Map.get(entry, field),
          is_binary(text),
          do: text

    declared =
      [PhoenixKitConsole.permission_metadata().label] ++
        Enum.map(PhoenixKitConsole.admin_tabs(), & &1.label) ++
        Enum.map(PhoenixKitConsole.settings_tabs(), & &1.label) ++ types

    assert Enum.sort(Enum.uniq(declared)) == Enum.sort(PhoenixKitConsole.translatable_labels())
  end

  test "every pinned label has a real et and ru translation" do
    for locale <- ~w(et ru), label <- PhoenixKitConsole.translatable_labels() do
      Gettext.put_locale(@backend, locale)
      translated = Gettext.dgettext(@backend, "default", label)
      assert translated != label, "#{inspect(label)} is untranslated in #{locale}"
    end
  end

  test "core's tab renderer translates a sidebar label through this backend" do
    team = Enum.find(PhoenixKitConsole.admin_tabs(), &(&1.id == :admin_console_site_team))

    Gettext.put_locale(@backend, "et")
    assert Tab.localized_label(team) == "Meeskond"

    Gettext.put_locale(@backend, "ru")
    assert Tab.localized_label(team) == "Команда"

    Gettext.put_locale(@backend, "en")
    assert Tab.localized_label(team) == "Team"
  end

  test "every extracted msgid resolves to a translation in et and ru" do
    # Enumerate from the template the extractor wrote, then ask the real backend.
    # `lgettext/5` answers `{:default, _}` for a msgid with no translation (an empty
    # msgstr, or a fuzzy one, which Gettext ignores) and `{:ok, _}` /
    # `{:missing_bindings, _, _}` for one that has it.
    messages = Expo.PO.parse_file!("priv/gettext/default.pot").messages
    assert length(messages) > 150

    untranslated =
      for locale <- ~w(et ru), message <- messages, reduce: [] do
        acc ->
          msgid = IO.iodata_to_binary(message.msgid)

          result =
            case message do
              %Expo.Message.Plural{msgid_plural: plural} ->
                @backend.lngettext(
                  locale,
                  "default",
                  nil,
                  msgid,
                  IO.iodata_to_binary(plural),
                  5,
                  %{}
                )

              %Expo.Message.Singular{} ->
                @backend.lgettext(locale, "default", nil, msgid, %{})
            end

          if match?({:default, _}, result), do: [{locale, msgid} | acc], else: acc
      end

    assert untranslated == []
  end

  test "the package ships its catalogue" do
    assert "priv" in Mix.Project.config()[:package][:files]
    assert File.exists?("priv/gettext/default.pot")
  end
end
