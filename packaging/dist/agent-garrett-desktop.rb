cask "agent-garrett-desktop" do
  version "1.1.70"
  sha256 arm:          "21eb568747bfde585a19cbb25c60a9c9ebfe8a92494d56edb1366a41381f5ae0",
         intel:        "21eb568747bfde585a19cbb25c60a9c9ebfe8a92494d56edb1366a41381f5ae0",
         arm64_linux:  "d0870240fd5201f5004cf78b8e997a2a7378b910764db4c46fe11050919000c8",
         x86_64_linux: "1d1b7d37cba594add23f8f5c7714e69862553a20f0e143495581502f0ad59250"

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
