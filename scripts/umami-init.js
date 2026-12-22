// Pierwsza konfiguracja Umami (usluga umami-init w docker-compose.statystyki.yml).
//
// Idempotentny, rusza przy kazdym `make up`:
//   1. zmienia haslo konta `admin` z domyslnego (umami) na UMAMI_ADMIN_PASSWORD,
//   2. zaklada strone o identyfikatorze UMAMI_WEBSITE_ID, jesli jej nie ma.
// Hasel nie wypisuje. Kod wyjscia != 0 niczego nie zatrzymuje.

const BAZA = process.env.UMAMI_URL + '/api';
const HASLO = process.env.UMAMI_ADMIN_PASSWORD;
const STRONA = process.env.UMAMI_WEBSITE_ID;
const DOMYSLNE = 'umami';
const CZEKAJ_MS = Number(process.env.UMAMI_INIT_CZEKAJ_S || 300) * 1000;

const sen = ms => new Promise(r => setTimeout(r, ms));

class Blad extends Error {}

async function api(metoda, sciezka, { token, dane } = {}) {
  const odp = await fetch(BAZA + sciezka, {
    method: metoda,
    headers: {
      'content-type': 'application/json',
      ...(token && { authorization: `Bearer ${token}` }),
    },
    body: dane && JSON.stringify(dane),
    signal: AbortSignal.timeout(15000),
  });
  const tekst = await odp.text();
  let tresc = null;
  try {
    tresc = JSON.parse(tekst);
  } catch (e) {
    if (!(e instanceof SyntaxError)) throw e;
    // odpowiedz bez JSON-a (np. strona bledu) - wystarczy kod HTTP
  }
  return { kod: odp.status, tresc };
}

async function czekajNaUmami() {
  const koniec = Date.now() + CZEKAJ_MS;
  let ostatni = '';
  while (Date.now() < koniec) {
    try {
      const { kod } = await api('GET', '/heartbeat');
      if (kod === 200) return;
      ostatni = `HTTP ${kod}`;
    } catch (e) {
      ostatni = e.cause?.code || e.message; // jeszcze nie wstalo - probujemy dalej
    }
    await sen(3000);
  }
  throw new Blad(`Umami nie odpowiada (${ostatni})`);
}

// Token albo null, gdy haslo nie pasuje.
async function zaloguj(password) {
  const { kod, tresc } = await api('POST', '/auth/login', {
    dane: { username: 'admin', password },
  });
  if (kod === 401) return null;
  if (kod !== 200) throw new Blad(`logowanie: HTTP ${kod}`);
  if (!tresc?.token) {
    throw new Blad('logowanie bez tokenu (wlaczone logowanie dwuskladnikowe?)');
  }
  return tresc.token;
}

async function ustalHaslo() {
  const token = await zaloguj(HASLO);
  if (token) return token;

  const domyslny = await zaloguj(DOMYSLNE);
  if (!domyslny) {
    throw new Blad(
      'haslo admina jest inne niz UMAMI_ADMIN_PASSWORD w .env (zmienione w panelu?)' +
        ' - wpisz aktualne do .env i powtorz make up',
    );
  }
  const { kod } = await api('POST', '/me/password', {
    token: domyslny,
    dane: { currentPassword: DOMYSLNE, newPassword: HASLO },
  });
  if (kod !== 200) throw new Blad(`zmiana hasla: HTTP ${kod}`);
  console.log('umami-init: zmieniono domyslne haslo admina');

  // Zmiana hasla uniewaznia token.
  const nowy = await zaloguj(HASLO);
  if (!nowy) throw new Blad('nowe haslo nie dziala');
  return nowy;
}

async function zalozStrone(token) {
  const jest = await api('GET', `/websites/${STRONA}`, { token });
  if (jest.kod === 200 && jest.tresc?.id) {
    console.log('umami-init: strona juz istnieje');
    return;
  }
  const domena = (process.env.BPP_HOSTNAMES || '').split(',')[0].trim() || 'localhost';
  const { kod, tresc } = await api('POST', '/websites', {
    token,
    dane: { id: STRONA, name: 'BPP', domain: domena },
  });
  if (kod !== 200 || tresc?.id !== STRONA) {
    throw new Blad(`zakladanie strony: HTTP ${kod} ${JSON.stringify(tresc?.error ?? '')}`);
  }
  console.log(`umami-init: zalozono strone BPP (${domena})`);
}

(async () => {
  if (!HASLO || !STRONA) {
    throw new Blad('brak UMAMI_ADMIN_PASSWORD albo DJANGO_BPP_UMAMI_WEBSITE_ID w .env');
  }
  await czekajNaUmami();
  await zalozStrone(await ustalHaslo());
})().catch(e => {
  console.error('umami-init: BLAD:', e instanceof Blad ? e.message : e);
  process.exitCode = 1;
});
