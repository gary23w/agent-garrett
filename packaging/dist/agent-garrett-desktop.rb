cask "agent-garrett-desktop" do
  version "1.1.54"
  sha256 arm:          "678a5c4c626d01bff76656ed23b8196e445d65a6d36c91a0cfbbc16f38bf90e8",
         intel:        "678a5c4c626d01bff76656ed23b8196e445d65a6d36c91a0cfbbc16f38bf90e8",
         arm64_linux:  "f6f277b89f14544d71ebc9941a13f160755f30b39325625d1c4e2dc882d663e2",
         x86_64_linux: "c5bb4980482a560a6a405ad94840141f3fbec453be0ba5b81233e0f54257f293"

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
