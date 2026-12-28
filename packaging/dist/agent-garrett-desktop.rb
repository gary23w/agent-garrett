cask "agent-garrett-desktop" do
  version "1.1.75"
  sha256 arm:          "479a8bf03c790d8684a684fe67030152ef7a28d16279fe2664364289a0dc372b",
         intel:        "479a8bf03c790d8684a684fe67030152ef7a28d16279fe2664364289a0dc372b",
         arm64_linux:  "b921c02408e669fc4a51309062b505e2d036391c19424cac8486bd9e19aabe44",
         x86_64_linux: "d34a0fdedd667d8c9be4f9c388b6bb23794e018f5d8e381cebf43fc1351e250f"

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
