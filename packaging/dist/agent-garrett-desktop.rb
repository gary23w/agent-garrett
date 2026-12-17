cask "agent-garrett-desktop" do
  version "1.1.62"
  sha256 arm:          "bf4edfa8c6cd0b763e51bc321d24c0eb7c289cfe70b4a0940c521367586658bb",
         intel:        "bf4edfa8c6cd0b763e51bc321d24c0eb7c289cfe70b4a0940c521367586658bb",
         arm64_linux:  "fa88c5e058b406cf12ab62700c70d9d8388af59116b00a3511c8f26c1ebe99c7",
         x86_64_linux: "7a3252a0919153ac90ff60a4f294eb43fbb4edb0d7ffe7eb31a35fb493e7f4ed"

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
