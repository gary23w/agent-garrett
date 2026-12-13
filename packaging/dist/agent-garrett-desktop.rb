cask "agent-garrett-desktop" do
  version "1.1.52"
  sha256 arm:          "980bdb7446ae9840468411001a93bc5d3da17963492fb76b8a249f34ae22c6ad",
         intel:        "980bdb7446ae9840468411001a93bc5d3da17963492fb76b8a249f34ae22c6ad",
         arm64_linux:  "369e4e34baaa75240bcc085727f00d748f856ae2897ff58640e337cb36770676",
         x86_64_linux: "5ed0f2a75ed81c1abb53b4ae4f052c33a5cc9556996dea18d25d38e7ce7d62d0"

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
