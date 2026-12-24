import { StrictMode, useEffect } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import './index.css';
import { TonConnectUIProvider, useTonConnectUI } from '@tonconnect/ui-react';
import { AppErrorBoundary } from './components/AppErrorBoundary';

console.info('[FaucetX] Frontend startup initiated.');

window.addEventListener('unhandledrejection', (event) => {
  const reason = event.reason;
  if (reason instanceof Error) {
    console.error('Unhandled application promise rejection:', reason.name, reason.message);
  } else {
    console.error('Unhandled application promise rejection:', typeof reason);
  }
});

function TonConnectProviderDiagnostics() {
  useTonConnectUI();
  useEffect(() => {
    console.info('[FaucetX] TON Connect provider context initialized.');
  }, []);
  return null;
}

const rootElement = document.getElementById('root');

if (!rootElement) {
  const error = new Error('FaucetX root element #root was not found.');
  console.error('Unable to mount FaucetX:', error);
  document.body.textContent = 'FaucetX could not start. Please reload the page.';
} else {
  createRoot(rootElement).render(
    <StrictMode>
      <AppErrorBoundary>
        <TonConnectUIProvider manifestUrl={new URL('/tonconnect-manifest.json', window.location.origin).toString()}>
          <TonConnectProviderDiagnostics />
          <App />
        </TonConnectUIProvider>
      </AppErrorBoundary>
    </StrictMode>
  );
}
