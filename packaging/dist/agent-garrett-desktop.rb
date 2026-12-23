cask "agent-garrett-desktop" do
  version "1.1.66"
  sha256 arm:          "4f56b84609e4d0ea84826b2a0077747d4668e898520009c7db5ab1cfa0081251",
         intel:        "4f56b84609e4d0ea84826b2a0077747d4668e898520009c7db5ab1cfa0081251",
         arm64_linux:  "8943190fc96542e695b37094c9cdb7b27452ae92774f1037129fef1ef2585795",
         x86_64_linux: "4549de2bb989f201170ccea60275be62a5791a17acef10ad4617b63bf02b2776"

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
