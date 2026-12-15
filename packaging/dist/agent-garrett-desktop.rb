cask "agent-garrett-desktop" do
  version "1.1.60"
  sha256 arm:          "725978d7df9656c2a3976cc7c854b8ecfe4582abd3e6e0f4c3c67193f0b9774c",
         intel:        "725978d7df9656c2a3976cc7c854b8ecfe4582abd3e6e0f4c3c67193f0b9774c",
         arm64_linux:  "c8a5076636beae1bc1f4b451416e4ebc85f53217c0591989e3b2b9306d82943b",
         x86_64_linux: "60d8023ef098b11ac1b549863fde5d193bcae1945e2342c22f3be6597d1de35c"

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
