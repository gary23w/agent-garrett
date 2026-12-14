cask "agent-garrett-desktop" do
  version "1.1.55"
  sha256 arm:          "69cf29d3213552115e458c874618e67bcd12ce433cda85f83fd19400f46479f5",
         intel:        "69cf29d3213552115e458c874618e67bcd12ce433cda85f83fd19400f46479f5",
         arm64_linux:  "d46914552571a5674e52b269f1098c4a7ba80fd3ecc12ac497596241301e798c",
         x86_64_linux: "4fb75618cc784a96dcc24adfb85b0cbda0dc08d3ae9908f5c2421a46ba65b54e"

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
