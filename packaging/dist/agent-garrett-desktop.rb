cask "agent-garrett-desktop" do
  version "1.1.56"
  sha256 arm:          "8ccd83232baa8ec3611c9baada4abdb0cf20d93103e9c2871fb282dd587e1a55",
         intel:        "8ccd83232baa8ec3611c9baada4abdb0cf20d93103e9c2871fb282dd587e1a55",
         arm64_linux:  "f337ef08698d6b4e07c35c70ec9b630de2d1a197975f94bf7d6d1045346a6ee7",
         x86_64_linux: "1d3843e990389aa4a21180455d1ac05727d3c5c12d342637c610bdfc6b26c330"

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
