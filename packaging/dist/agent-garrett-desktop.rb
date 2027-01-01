cask "agent-garrett-desktop" do
  version "1.1.80"
  sha256 arm:          "ba2524e8148f2fdc00000af376d6b50312b093111887497b1cd069e5e11ccefb",
         intel:        "ba2524e8148f2fdc00000af376d6b50312b093111887497b1cd069e5e11ccefb",
         arm64_linux:  "ceca7f4a50b80702ac37776b23659371bf995e10b2f69eb38b37f97c4926829c",
         x86_64_linux: "049fc5039957d04696a971e02730f20b5c2e61785df2ff79abbf905cc09b24ef"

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
