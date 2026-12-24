import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import './index.css';
import { TonConnectUIProvider } from '@tonconnect/ui-react';
import { AppErrorBoundary } from './components/AppErrorBoundary';

window.addEventListener('unhandledrejection', (event) => {
  console.error('Unhandled application promise rejection:', event.reason);
});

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
          <App />
        </TonConnectUIProvider>
      </AppErrorBoundary>
    </StrictMode>
  );
}
