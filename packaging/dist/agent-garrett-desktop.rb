cask "agent-garrett-desktop" do
  version "1.1.53"
  sha256 arm:          "defa7abccad07a920606d579353d6b7ee95a2dd3e5bdbd472077b6070142cbc5",
         intel:        "defa7abccad07a920606d579353d6b7ee95a2dd3e5bdbd472077b6070142cbc5",
         arm64_linux:  "b458486557df308872754d017dd89c697279750a1088b516ea34275233f9e308",
         x86_64_linux: "ab2f80269b954e3364941c185d899175157781aeabcd75cfc2392d9b4eb0b403"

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
