cask "agent-garrett-desktop" do
  version "1.1.63"
  sha256 arm:          "6ebb0673af3fc6a197241879a9599cd3d70a6a9b44c27b55248f8b2b7de646cb",
         intel:        "6ebb0673af3fc6a197241879a9599cd3d70a6a9b44c27b55248f8b2b7de646cb",
         arm64_linux:  "179b2b05e87688b457cd4cc12b83260010b7cefa79d244930e7447aa0b005d99",
         x86_64_linux: "82d701544ada71e1f0945939babdd4463dcfe762acc25442fd70fafa95908cc5"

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
