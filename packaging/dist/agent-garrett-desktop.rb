cask "agent-garrett-desktop" do
  version "1.1.74"
  sha256 arm:          "6142ee2b4c27b8c373043c37b74a11492314c4455a6f8a9c8fb76edb796d7625",
         intel:        "6142ee2b4c27b8c373043c37b74a11492314c4455a6f8a9c8fb76edb796d7625",
         arm64_linux:  "c6240c3b4df67f14160817c883f914410d26b5cf5dd6460f02b947c934929089",
         x86_64_linux: "39bc6d081f8e9a2884fc8ccc2427ca16169b4c6fd8e058f3ba0c0bae8e742c31"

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
