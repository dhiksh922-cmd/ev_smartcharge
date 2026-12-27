(function () {
  // dismiss + auto-hide flash messages
  document.querySelectorAll('.flash').forEach(function (el) {
    setTimeout(function () { el.remove(); }, 7000);
  });
  document.addEventListener('click', function (e) {
    var d = e.target.closest('[data-dismiss]');
    if (d) d.closest('.flash').remove();
  });
  // mobile sidebar
  var burger = document.getElementById('burger'), side = document.getElementById('side');
  if (burger && side) {
    burger.addEventListener('click', function () { side.classList.toggle('open'); });
    document.addEventListener('click', function (e) {
      if (side.classList.contains('open') && !side.contains(e.target) && !burger.contains(e.target)) side.classList.remove('open');
    });
  }
  // theme toggle: light by default, dark on request (remembered per browser; works without storage)
  var root = document.documentElement;
  try { var t = localStorage.getItem('theme'); if (t) root.setAttribute('data-theme', t); } catch (e) {}
  var tb = document.getElementById('theme');
  if (tb) tb.addEventListener('click', function () {
    var next = root.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
    root.setAttribute('data-theme', next);
    try { localStorage.setItem('theme', next); } catch (e) {}
  });
})();

(function () {
  // scroll reveal (content stays visible without JS thanks to the .js guard)
  document.documentElement.classList.add('js');
  var els = document.querySelectorAll('.reveal');
  if (!('IntersectionObserver' in window)) { els.forEach(function (e) { e.classList.add('in'); }); }
  else {
    var io = new IntersectionObserver(function (en) { en.forEach(function (x) { if (x.isIntersecting) { x.target.classList.add('in'); io.unobserve(x.target); } }); }, { threshold: .12 });
    els.forEach(function (e) { io.observe(e); });
  }
  // hero slides: ghost word, dots, counter, caption
  var stage = document.getElementById('stage'); if (!stage) return;
  var ghost = stage.querySelectorAll('.ghost span'), dots = stage.querySelectorAll('.dots li');
  var capn = document.getElementById('capn'), capt = document.getElementById('capt');
  var text = ['Find: ranked by distance, free bays, speed and price.', 'Book: reserve a bay, or join the queue and get a message.', 'Scan: the QR on the charger checks booking and connector.', 'Charge: energy and cost build up live. Speed is simulated.', 'Earn: pay by wallet, UPI or card. Every ₹10 earns a point.'];
  var calls = [['Nearest free bay \u00b7 1.6 km','Battery 24%','120 kW'],['Slot 9:00 am \u00b7 held','Bay EVSC01-3','CCS2'],['QR verified','Connector match','Ready'],['47% \u00b7 9.3 kWh','\u20b9106.95 so far','Peak 6 pm'],['Paid by wallet','+24 reward points','Receipt sent']];
  var ct = [document.getElementById('c1'),document.getElementById('c2'),document.getElementById('c3')];
  var i = 0;
  function show(n) {
    ghost[i].classList.remove('on'); dots[i].classList.remove('on'); i = n;
    ghost[i].classList.add('on'); dots[i].classList.add('on'); capn.textContent = '0' + (i + 1);
    capt.classList.add('out'); ct.forEach(function(e,k){ if(e){ e.style.opacity=0; setTimeout(function(){ e.textContent=calls[i][k]; e.style.opacity=1; },420);} }); setTimeout(function () { capt.textContent = text[i]; capt.classList.remove('out'); }, 420);
  }
  if (!window.matchMedia('(prefers-reduced-motion: reduce)').matches) setInterval(function () { show((i + 1) % 5); }, 3800);
})();

(function () {
  // "Use my location" buttons
  var meta = document.querySelector('meta[name="csrf"]');
  document.querySelectorAll('[data-geo]').forEach(function (b) {
    b.addEventListener('click', function () {
      if (!navigator.geolocation) { alert('Your browser cannot share its location. Pick a city instead.'); return; }
      b.disabled = true;
      navigator.geolocation.getCurrentPosition(function (p) {
        var body = new URLSearchParams({lat: p.coords.latitude, lng: p.coords.longitude, label: 'Your location'});
        fetch('/api/location', {method: 'POST', body: body, credentials: 'same-origin', headers: {'X-CSRF-Token': meta ? meta.content : ''}})
          .then(function () { location.reload(); });
      }, function () { b.disabled = false; alert('Location was not shared. Pick a city instead.'); });
    });
  });
})();
