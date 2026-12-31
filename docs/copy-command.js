if (navigator.clipboard) for (const block of document.querySelectorAll('.command')) {
  const button = document.createElement('button')
  button.type = 'button'
  button.textContent = 'Copy'
  button.setAttribute('aria-live','polite')
  button.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(block.querySelector('code').textContent)
      button.textContent = 'Copied'
    } catch { button.textContent = 'Select text to copy' }
    setTimeout(() => { button.textContent = 'Copy' }, 2400)
  })
  block.append(button)
}
