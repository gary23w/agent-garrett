cask "agent-garrett-desktop" do
  version "1.1.72"
  sha256 arm:          "257e38208b5780a2c202177f3c45eb54aac2e3bce3a9767d63064e5c8be7b6cc",
         intel:        "257e38208b5780a2c202177f3c45eb54aac2e3bce3a9767d63064e5c8be7b6cc",
         arm64_linux:  "90262061bb347160366ef3388d5d9c6929c89911e5818c38c1588fc0ac24fd29",
         x86_64_linux: "0d1ca488f418914274e6c8f1560efb95051a127cfc4f6f82ecbeb16d8d8428f3"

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
