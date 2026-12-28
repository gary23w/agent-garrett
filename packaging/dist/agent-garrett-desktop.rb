cask "agent-garrett-desktop" do
  version "1.1.77"
  sha256 arm:          "41ff8187b2fbaa4de8e16b134d979213c638875663035f5161c1ef3cdc2a96dc",
         intel:        "41ff8187b2fbaa4de8e16b134d979213c638875663035f5161c1ef3cdc2a96dc",
         arm64_linux:  "f00222107aee6e996d48d1ea4885d918d76d0892d2e29cbc8fbc4a0a90564db7",
         x86_64_linux: "2168cc18b8965ee4745f6dd96a9fd9e39f0dbf93c5d0fec3fcd5700535e27d94"

  on_macos do
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-universal-macos.zip"
    depends_on macos: :ventura

    app "Agent Garrett.app"
  end
  on_linux do
    cpu = on_arch_conditional arm: "aarch64", intel: "x86_64"
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-#{cpu}.AppImage"

    app_image "Agent-Garrett-#{version}-#{cpu}.AppImage", target: "Agent-Garrett.AppImage"
  end

  name "Agent Garrett"
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"

  caveats <<~EOS
    Quit Agent Garrett before changing installations. This app shares the
    Homebrew formula's profile in ~/.local/share/garrett/data. Hosted AI
    requires an active plan. Apple has not notarized the Mac application.
    macOS may prevent it from opening.
  EOS
end
