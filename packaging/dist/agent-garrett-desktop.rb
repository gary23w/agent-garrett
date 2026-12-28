cask "agent-garrett-desktop" do
  version "1.1.73"
  sha256 arm:          "53d57ac7dc5383f9d6e9c7001c0ec92c1a2508564e78fa92586f68e22c93ef33",
         intel:        "53d57ac7dc5383f9d6e9c7001c0ec92c1a2508564e78fa92586f68e22c93ef33",
         arm64_linux:  "19d7f3c8313563d43ba1c4a869cd5c29a15040abc5bded44ce8ac39085b15f6b",
         x86_64_linux: "70459167f075063fb7031f4074e3809ceb75fe927f529c1bb8fb14c5e85dcd23"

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
