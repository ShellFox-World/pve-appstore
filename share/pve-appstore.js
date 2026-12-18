/*
 * pve-appstore : onglet « App Store » sur chaque nœud Proxmox VE.
 * Catalogue : community-scripts.org + scripts bash locaux (/etc/pve-appstore).
 * Les installations passent par la console xterm de Proxmox (termproxy, cmd=appstore).
 */
// Pas de 'use strict' ici : callParent() d'ExtJS lit Function.caller, interdit en mode strict.
(function () {

    const CATALOG_URL = '/pve2/js/pve-appstore-catalog.json';
    const TYPE_LABELS = {
        lxc: 'Conteneur LXC',
        vm: 'VM',
        pve: 'Outil hôte',
        addon: 'Add-on',
        turnkey: 'TurnKey',
        local: 'Script local',
    };
    const NOTE_ICONS = { warning: 'fa-exclamation-triangle', info: 'fa-info-circle', danger: 'fa-ban' };

    const css = `
.pas-cards { padding: 10px; }
.pas-card { display: inline-block; vertical-align: top; width: 250px; height: 112px; margin: 6px;
  padding: 10px; border: 1px solid rgba(128,128,128,.35); border-radius: 6px; cursor: pointer;
  overflow: hidden; box-sizing: border-box; }
.pas-card:hover, .pas-card.x-item-selected { border-color: #3892d4; box-shadow: 0 0 0 1px #3892d4; }
.pas-head { display: flex; align-items: center; gap: 10px; }
.pas-logo { width: 36px; height: 36px; object-fit: contain; flex: none; }
.pas-logo-ph { width: 36px; height: 36px; flex: none; font-size: 26px; text-align: center; opacity: .5; }
.pas-name { font-weight: 600; font-size: 13px; line-height: 1.2; }
.pas-badges { margin-top: 3px; }
.pas-badge { display: inline-block; font-size: 10px; padding: 0 5px; border-radius: 3px; margin-right: 3px;
  background: rgba(128,128,128,.2); }
.pas-badge.local { background: rgba(56,146,212,.25); }
.pas-desc { margin-top: 7px; font-size: 11px; opacity: .8; line-height: 1.35; display: -webkit-box;
  -webkit-line-clamp: 3; -webkit-box-orient: vertical; overflow: hidden; }
.pas-detail { padding: 14px 18px; line-height: 1.5; }
.pas-detail h2 { margin: 0 0 4px; }
.pas-detail .pas-logo { width: 56px; height: 56px; }
.pas-detail table { border-collapse: collapse; margin: 10px 0; }
.pas-detail td { padding: 2px 14px 2px 0; vertical-align: top; }
.pas-detail td:first-child { opacity: .7; white-space: nowrap; }
.pas-note { margin: 4px 0; }
.pas-note.warning .fa { color: #e0a000; } .pas-note.danger .fa { color: #d23; } .pas-note.info .fa { color: #3892d4; }
`;
    const style = document.createElement('style');
    style.textContent = css;
    document.head.appendChild(style);

    const enc = (s) => Ext.htmlEncode(s === undefined || s === null ? '' : String(s));
    const isRoot = () => Proxmox.UserName === 'root@pam';
    // texte des notes : `code` -> <code>, liens nus cliquables
    const fmtNote = (t) =>
        enc(t)
            .replace(/`([^`]+)`/g, '<code>$1</code>')
            .replace(/(https?:\/\/[^\s<]+)/g, '<a href="$1" target="_blank" rel="noopener">$1</a>');
    const safeUrl = (u) => (u && /^https?:\/\//.test(u) ? enc(u) : '');
    const b64url = (s) =>
        btoa(unescape(encodeURIComponent(s))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

    function defaultRes(app, variant) {
        let v = app.variants[variant] || app.variants[Object.keys(app.variants)[0]];
        return v.resources || {};
    }

    // ---------------------------------------------------------------- console
    function openConsole(nodename, title, opts, onClose) {
        let cons = Ext.create('PVE.noVncConsole', {
            consoleType: 'cmd',
            cmd: 'appstore',
            cmdOpts: opts.join('\0'),
            xtermjs: true,
            nodename: nodename,
        });
        let win = Ext.create('Ext.window.Window', {
            title: title,
            width: Math.min(1000, window.innerWidth - 40),
            height: Math.min(640, window.innerHeight - 40),
            layout: 'fit',
            maximizable: true,
            constrain: true,
            items: [cons],
            listeners: {
                show: () => cons.fireEvent('activate', cons),
                beforeclose: () => {
                    if (opts[0] !== 'install' || win.confirmedClose) return true;
                    Ext.Msg.confirm(
                        'Fermer la console ?',
                        'Si le script tourne encore, fermer cette fenêtre l\'arrête. Le journal reste dans /var/log/pve-appstore/.',
                        (btn) => {
                            if (btn === 'yes') {
                                win.confirmedClose = true;
                                win.close();
                            }
                        },
                    );
                    return false;
                },
                close: () => onClose && onClose(),
            },
        });
        win.show();
        return win;
    }

    // ------------------------------------------------------ installation rapide
    function openQuickInstall(app, nodename) {
        let variants = Object.keys(app.variants);
        let res = defaultRes(app, variants[0]);
        let hostname = app.slug.replace(/^local-/, '').replace(/[^a-z0-9-]/g, '-').replace(/^-+|-+$/g, '').slice(0, 60) || 'ct';

        let form = Ext.create('Ext.form.Panel', {
            bodyPadding: 12,
            border: false,
            fieldDefaults: { labelWidth: 150, anchor: '100%' },
            layout: 'anchor',
            items: [
                {
                    xtype: 'combobox',
                    name: 'variant',
                    fieldLabel: 'Variante',
                    hidden: variants.length < 2,
                    editable: false,
                    store: variants.map((v) => [v, v === 'default' ? 'Debian / standard' : v === 'alpine' ? 'Alpine (léger)' : v]),
                    value: variants[0],
                    listeners: {
                        change: (f, v) => {
                            let r = defaultRes(app, v);
                            let fm = form.getForm();
                            if (r.cpu) fm.findField('cpu').setValue(r.cpu);
                            if (r.ram) fm.findField('ram').setValue(r.ram);
                            if (r.hdd) fm.findField('disk').setValue(r.hdd);
                        },
                    },
                },
                { xtype: 'textfield', name: 'hostname', fieldLabel: 'Nom d\'hôte', value: hostname, allowBlank: false,
                  regex: /^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$/ },
                { xtype: 'pveGuestIDSelector', name: 'ctid', fieldLabel: 'ID du conteneur', guestType: 'lxc',
                  loadNextFreeID: true, validateExists: false },
                {
                    xtype: 'fieldcontainer',
                    fieldLabel: 'CPU / RAM (Mo) / Disque (Go)',
                    layout: 'hbox',
                    defaults: { flex: 1, margin: '0 6 0 0', allowDecimals: false },
                    items: [
                        { xtype: 'numberfield', name: 'cpu', minValue: 1, maxValue: 128, value: res.cpu || 1 },
                        { xtype: 'numberfield', name: 'ram', minValue: 64, step: 256, value: res.ram || 512 },
                        { xtype: 'numberfield', name: 'disk', minValue: 1, value: res.hdd || 4, margin: 0 },
                    ],
                },
                { xtype: 'pveStorageSelector', name: 'storage', fieldLabel: 'Stockage du disque', nodename: nodename,
                  storageContent: 'rootdir', autoSelect: true, allowBlank: false },
                { xtype: 'pveStorageSelector', name: 'tstorage', fieldLabel: 'Stockage des templates', nodename: nodename,
                  storageContent: 'vztmpl', autoSelect: true, allowBlank: false },
                { xtype: 'PVE.form.BridgeSelector', name: 'brg', fieldLabel: 'Bridge réseau', nodename: nodename,
                  allowBlank: false },
                {
                    xtype: 'radiogroup',
                    fieldLabel: 'Adresse IPv4',
                    columns: 2,
                    items: [
                        { boxLabel: 'DHCP', name: 'ipmode', inputValue: 'dhcp', checked: true },
                        { boxLabel: 'Statique', name: 'ipmode', inputValue: 'static' },
                    ],
                    listeners: {
                        change: (g, v) => {
                            let st = v.ipmode === 'static';
                            ['ip', 'gw'].forEach((n) => {
                                let f = form.getForm().findField(n);
                                f.setDisabled(!st);
                            });
                        },
                    },
                },
                { xtype: 'textfield', name: 'ip', fieldLabel: 'IP/CIDR', emptyText: '192.168.1.50/24', disabled: true,
                  allowBlank: false, regex: /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/ },
                { xtype: 'textfield', name: 'gw', fieldLabel: 'Passerelle', emptyText: '192.168.1.1', disabled: true,
                  allowBlank: false, regex: /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/ },
                { xtype: 'numberfield', name: 'vlan', fieldLabel: 'VLAN (optionnel)', minValue: 1, maxValue: 4094,
                  allowDecimals: false },
                { xtype: 'textfield', inputType: 'password', name: 'pw', fieldLabel: 'Mot de passe root',
                  emptyText: 'vide = connexion automatique en console', minLength: 5 },
                { xtype: 'proxmoxcheckbox', name: 'unpriv', fieldLabel: 'Non privilégié', checked: !app.privileged },
                { xtype: 'displayfield', userCls: 'pmx-hint',
                  value: 'Le script tourne en mode « défaut » avec ces réglages, sans aucune question. Pour tout personnaliser, utilise « Installer (terminal) ».' },
            ],
        });

        let win = Ext.create('Ext.window.Window', {
            title: `Installation rapide : ${enc(app.name)}`,
            width: 560,
            modal: true,
            layout: 'fit',
            items: [form],
            buttons: [
                { text: gettext('Cancel'), handler: () => win.close() },
                {
                    text: 'Installer',
                    iconCls: 'fa fa-download',
                    handler: () => {
                        let fm = form.getForm();
                        if (!fm.isValid()) return;
                        let v = fm.getValues();
                        let opts = ['install', app.key, 'quick', `variant=${v.variant || variants[0]}`];
                        const add = (k, val) => {
                            if (val !== undefined && val !== null && val !== '') opts.push(`${k}=${val}`);
                        };
                        add('hostname', v.hostname);
                        add('ctid', v.ctid);
                        add('cpu', v.cpu);
                        add('ram', v.ram);
                        add('disk', v.disk);
                        add('storage', v.storage);
                        add('tstorage', v.tstorage);
                        add('brg', v.brg);
                        if (v.ipmode === 'static') {
                            add('net', v.ip);
                            add('gw', v.gw);
                        } else {
                            add('net', 'dhcp');
                        }
                        add('vlan', v.vlan);
                        add('unpriv', v.unpriv ? '1' : '0');
                        if (v.pw) add('pw', b64url(v.pw));
                        win.close();
                        openConsole(nodename, `Installation : ${enc(app.name)}`, opts);
                    },
                },
            ],
        });
        win.show();
    }

    // ------------------------------------------- formulaires des scripts maison
    // Champs déclarés dans l'en-tête du script :
    //   # appstore.field: VAR | Libellé | type[:options] | défaut | aide
    // Types : text, number, password, checkbox, select:a=A,b=B, bridge, bridges,
    //         storage:<contenu>, vmid:<qemu|lxc>, lans (tableau nom / réseau / VLAN).
    const hasFields = (app) => Array.isArray(app.fields) && app.fields.length > 0;
    const isAuto = (v) => v === undefined || v === null || v === '' || v === 'auto';
    const LAN_NAME = /^[a-z][a-z0-9-]{0,14}$/;
    const CIDR4 = /^(25[0-5]|2[0-4]\d|1?\d?\d)(\.(25[0-5]|2[0-4]\d|1?\d?\d)){3}\/([0-9]|[12]\d|3[0-2])$/;

    function parseLans(s) {
        return (s || '').split(/[;\n]+/).map((x) => x.trim()).filter(Boolean).map((x) => {
            let [name, cidr, vlan] = x.split(':');
            return { name: name || '', cidr: cidr || '', vlan: vlan && vlan !== '-' ? vlan : '' };
        });
    }

    // « LAN Prod é_1 » -> « lan-prod-e-1 » : minuscules, sans accents, tirets, 15 car. max
    function normLanName(v) {
        let n = String(v).normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase()
            .replace(/[^a-z0-9-]+/g, '-').replace(/-+/g, '-').replace(/^[-0-9]+/, '').replace(/-+$/, '');
        return n.slice(0, 15).replace(/-+$/, '');
    }

    function lansField(f) {
        let store = Ext.create('Ext.data.Store', {
            fields: ['name', 'cidr', 'vlan'],
            data: parseLans(isAuto(f.default) ? '' : f.default),
        });
        let grid = Ext.create('Ext.grid.Panel', {
            store: store,
            height: 170,
            border: true,
            plugins: {
                ptype: 'cellediting',
                clicksToEdit: 1,
                listeners: {
                    // l'éditeur n'est jamais bloquant : on normalise ce qui a été tapé
                    edit: (ed, ctx) => {
                        let v = String(ctx.value === null || ctx.value === undefined ? '' : ctx.value);
                        if (ctx.field === 'name') ctx.record.set('name', normLanName(v));
                        else if (ctx.field === 'cidr') ctx.record.set('cidr', v.replace(/\s+/g, ''));
                        else if (ctx.field === 'vlan') ctx.record.set('vlan', v.replace(/\s+/g, ''));
                    },
                },
            },
            columns: [
                { text: 'Nom', dataIndex: 'name', flex: 1, editor: { xtype: 'textfield', selectOnFocus: true },
                  renderer: (v) => (LAN_NAME.test(v) ? enc(v) : `<span style="color:#e55">${enc(v) || '(vide)'}</span>`) },
                { text: 'Réseau (CIDR)', dataIndex: 'cidr', flex: 1.4, editor: { xtype: 'textfield', selectOnFocus: true },
                  renderer: (v) => (CIDR4.test(v) ? enc(v) : `<span style="color:#e55">${enc(v) || '(vide)'}</span>`) },
                { text: 'VLAN', dataIndex: 'vlan', width: 90, editor: { xtype: 'textfield', selectOnFocus: true },
                  renderer: (v) => {
                      if (v === '' || v === null || v === undefined) return '<span style="opacity:.5">bridge dédié</span>';
                      return /^\d+$/.test(v) && +v >= 1 && +v <= 4094 ? enc(v) : `<span style="color:#e55">${enc(v)}</span>`;
                  } },
                { xtype: 'actioncolumn', width: 30, items: [{ iconCls: 'fa fa-trash-o', tooltip: 'Supprimer',
                  handler: (g, ri) => store.removeAt(ri) }] },
            ],
            tbar: [{
                text: 'Ajouter un LAN',
                iconCls: 'fa fa-plus',
                handler: () => {
                    let n = store.getCount();
                    let rec = store.add({ name: n ? `lan${n + 1}` : 'lan', cidr: `192.168.${10 * (n + 1)}.0/24`, vlan: '' })[0];
                    grid.getView().focusRow(rec);
                },
            }, '->', { xtype: 'tbtext', html: '<span style="opacity:.7">VLAN vide = bridge dédié, sinon VLAN sur un bridge commun</span>' }],
        });
        return {
            xtype: 'fieldcontainer',
            fieldLabel: enc(f.label),
            layout: 'fit',
            items: [grid],
            pasGet: () => {
                let rows = store.getRange().map((r) => r.data);
                let errs = [];
                let names = {};
                let vlans = {};
                rows.forEach((r, i) => {
                    let name = String(r.name || '').trim();
                    let cidr = String(r.cidr || '').trim();
                    let vlan = r.vlan === null || r.vlan === undefined ? '' : String(r.vlan).trim();
                    if (!LAN_NAME.test(name)) errs.push(`ligne ${i + 1} : nom invalide`);
                    if (names[name]) errs.push(`ligne ${i + 1} : nom en double`);
                    names[name] = 1;
                    if (!CIDR4.test(cidr)) errs.push(`ligne ${i + 1} : réseau invalide`);
                    if (vlan !== '') {
                        if (!/^\d+$/.test(vlan) || +vlan < 1 || +vlan > 4094) errs.push(`ligne ${i + 1} : VLAN invalide`);
                        if (vlans[vlan]) errs.push(`ligne ${i + 1} : VLAN en double`);
                        vlans[vlan] = 1;
                    }
                });
                if (!rows.length) errs.push('au moins un LAN');
                return {
                    errors: errs,
                    value: rows.map((r) => [String(r.name).trim(), String(r.cidr).trim(),
                        r.vlan ? String(r.vlan) : '-'].join(':')).join(';'),
                };
            },
        };
    }

    function fieldItem(f, nodename) {
        let base = { name: f.var, fieldLabel: enc(f.label) };
        let auto = isAuto(f.default);
        switch (f.type) {
            case 'number':
                return Object.assign(base, { xtype: 'numberfield', allowDecimals: false, value: auto ? null : +f.default,
                    emptyText: auto ? 'auto' : '' });
            case 'password':
                return Object.assign(base, { xtype: 'textfield', inputType: 'password', value: auto ? '' : f.default });
            case 'checkbox':
                return Object.assign(base, { xtype: 'proxmoxcheckbox',
                    checked: ['yes', 'oui', '1', 'true'].includes(String(f.default).toLowerCase()) });
            case 'select':
                return Object.assign(base, { xtype: 'combobox', editable: false, queryMode: 'local',
                    store: (f.options || []).map((o) => [o.value, o.label]),
                    value: auto ? (f.options || [{}])[0].value : f.default });
            case 'bridge':
                return Object.assign(base, { xtype: 'PVE.form.BridgeSelector', nodename: nodename,
                    allowBlank: true, emptyText: 'auto', value: auto ? '' : f.default });
            case 'bridges':
                return Object.assign(base, {
                    xtype: 'tagfield',
                    displayField: 'iface',
                    valueField: 'iface',
                    queryMode: 'local',
                    filterPickList: true,
                    emptyText: 'auto',
                    value: auto ? [] : f.default.split(','),
                    store: {
                        fields: ['iface', 'comments'],
                        autoLoad: true,
                        proxy: { type: 'proxmox', url: `/api2/json/nodes/${nodename}/network?type=any_bridge` },
                        sorters: 'iface',
                    },
                });
            case 'storage':
                return Object.assign(base, { xtype: 'pveStorageSelector', nodename: nodename, storageContent: f.content,
                    autoSelect: auto, allowBlank: true, value: auto ? undefined : f.default });
            case 'vmid':
                return Object.assign(base, { xtype: 'pveGuestIDSelector', guestType: f.guest || 'qemu',
                    loadNextFreeID: auto, validateExists: false, value: auto ? undefined : f.default });
            case 'lans':
                return Object.assign(lansField(f), { pasVar: f.var });
            default:
                return Object.assign(base, { xtype: 'textfield', value: auto ? '' : f.default, emptyText: auto ? 'auto' : '' });
        }
    }

    function openFieldForm(app, nodename) {
        let items = [];
        app.fields.forEach((f) => {
            items.push(fieldItem(f, nodename));
            if (f.help) items.push({ xtype: 'displayfield', userCls: 'pmx-hint', value: enc(f.help), margin: '-4 0 8 155' });
        });
        let form = Ext.create('Ext.form.Panel', {
            bodyPadding: 12,
            border: false,
            scrollable: true,
            fieldDefaults: { labelWidth: 150, anchor: '100%' },
            layout: 'anchor',
            items: items,
        });
        let win = Ext.create('Ext.window.Window', {
            title: `${enc(app.name)} : installation`,
            width: 680,
            maxHeight: window.innerHeight - 60,
            modal: true,
            layout: 'fit',
            items: [form],
            buttons: [
                { text: gettext('Cancel'), handler: () => win.close() },
                {
                    text: 'Installer',
                    iconCls: 'fa fa-download',
                    handler: () => {
                        if (!form.getForm().isValid()) return;
                        let values = form.getForm().getFieldValues();
                        let opts = ['install', app.key, 'quick'];
                        let errors = [];
                        app.fields.forEach((f) => {
                            let v;
                            if (f.type === 'lans') {
                                let c = form.items.findBy((i) => i.pasVar === f.var);
                                let r = c.pasGet();
                                errors.push(...r.errors.map((e) => `${f.label} : ${e}`));
                                v = r.value;
                            } else if (f.type === 'checkbox') {
                                v = values[f.var] ? 'yes' : 'no';
                            } else if (f.type === 'bridges') {
                                v = (values[f.var] || []).join(',');
                            } else {
                                v = values[f.var];
                                v = v === null || v === undefined ? '' : String(v);
                            }
                            opts.push(`f.${f.var}=${b64url(v)}`);
                        });
                        if (errors.length) {
                            Ext.Msg.alert('Formulaire incomplet', errors.map(enc).join('<br>'));
                            return;
                        }
                        if (opts.some((o) => o.length > 256)) {
                            Ext.Msg.alert('Formulaire', 'Une valeur est trop longue.');
                            return;
                        }
                        win.close();
                        openConsole(nodename, `Installation : ${enc(app.name)}`, opts);
                    },
                },
            ],
        });
        win.show();
    }

    // -------------------------------------------------------------- fiche app
    function openDetail(app, nodename) {
        let r = defaultRes(app, Object.keys(app.variants)[0]);
        let rows = [];
        const row = (k, v) => v && rows.push(`<tr><td>${k}</td><td>${v}</td></tr>`);
        row('Type', enc(TYPE_LABELS[app.type] || app.type));
        row('Catégories', enc((app.categories || []).join(', ')));
        if (app.source === 'local') row('Origine', enc(app.origin === 'local' ? '/etc/pve-appstore/scripts' : `dépôt ${app.origin}`));
        if (r.cpu || r.ram || r.hdd) {
            row('Ressources par défaut', `${r.cpu || '?'} vCPU · ${r.ram || '?'} Mo RAM · ${r.hdd || '?'} Go disque` +
                (r.os ? ` · ${enc(r.os)} ${enc(r.version || '')}` : ''));
        }
        if (Object.keys(app.variants).length > 1) row('Variantes', enc(Object.keys(app.variants).join(', ')));
        row('Port', app.port ? enc(app.port) : '');
        row('Version amont', enc(app.version));
        row('Identifiants', app.default_user ? `${enc(app.default_user)} / ${enc(app.default_passwd)}` : '');
        row('Mis à jour', enc(app.updated));
        row('Privilégié', app.privileged ? 'oui' : '');
        let links = [];
        if (safeUrl(app.website)) links.push(`<a href="${safeUrl(app.website)}" target="_blank" rel="noopener">Site</a>`);
        if (safeUrl(app.documentation)) links.push(`<a href="${safeUrl(app.documentation)}" target="_blank" rel="noopener">Documentation</a>`);
        if (safeUrl(app.page)) links.push(`<a href="${safeUrl(app.page)}" target="_blank" rel="noopener">Fiche community-scripts</a>`);
        let notes = (app.notes || [])
            .map((n) => `<div class="pas-note ${enc(n.type)}"><i class="fa fa-fw ${NOTE_ICONS[n.type] || NOTE_ICONS.info}"></i> ${fmtNote(n.text)}</div>`)
            .join('');
        let logo = safeUrl(app.logo)
            ? `<img class="pas-logo" src="${safeUrl(app.logo)}" onerror="this.style.display='none'">`
            : '<i class="fa fa-cube pas-logo-ph"></i>';
        let html = `<div class="pas-detail">
            <div class="pas-head">${logo}<div><h2>${enc(app.name)}</h2>${links.join(' · ')}</div></div>
            <p>${enc(app.description)}</p>
            <table>${rows.join('')}</table>
            ${notes}
            ${isRoot() ? '' : '<p class="pmx-hint">Seul root@pam peut lancer des installations (limite de la console Proxmox).</p>'}
        </div>`;

        let win = Ext.create('Ext.window.Window', {
            title: enc(app.name),
            width: 640,
            maxHeight: window.innerHeight - 60,
            scrollable: true,
            modal: true,
            html: html,
            buttons: [
                { text: gettext('Close'), handler: () => win.close() },
                {
                    text: 'Installer (terminal)',
                    iconCls: 'fa fa-terminal',
                    disabled: !isRoot(),
                    tooltip: 'Lance le script dans une console : tu réponds toi-même à ses menus',
                    handler: () => {
                        win.close();
                        openConsole(nodename, `Installation : ${enc(app.name)}`, ['install', app.key, 'terminal']);
                    },
                },
                {
                    text: hasFields(app) ? 'Formulaire d\'installation' : 'Installation rapide',
                    iconCls: hasFields(app) ? 'fa fa-list-alt' : 'fa fa-bolt',
                    hidden: !app.quick,
                    disabled: !isRoot(),
                    tooltip: 'Formulaire puis installation sans questions',
                    handler: () => {
                        win.close();
                        if (hasFields(app)) {
                            openFieldForm(app, nodename);
                        } else {
                            openQuickInstall(app, nodename);
                        }
                    },
                },
            ],
        });
        win.show();
    }

    // ------------------------------------------------------------------ panel
    // ------------------------------------------------------------- mes installations
    // Liste les VM / CT tagués « appstore » ; le détail (URL, identifiants) vient du bloc
    // « Accès · pve-appstore » de leurs Notes, lu avec les droits de l'utilisateur connecté.
    const ACCESS_HEAD = '#### 🔐 Accès · pve-appstore';
    function openInstalls(nodename) {
        let store = Ext.create('Ext.data.Store', {
            fields: ['id', 'vmid', 'name', 'type', 'node', 'status', 'tags'],
            sorters: 'vmid',
        });
        let detail = Ext.create('Ext.panel.Panel', {
            flex: 1,
            scrollable: true,
            bodyPadding: 12,
            html: '<span style="opacity:.6">Choisis une installation à gauche.</span>',
        });
        let selected = null;
        const load = () => Proxmox.Utils.API2Request({
            url: '/cluster/resources',
            params: { type: 'vm' },
            method: 'GET',
            success: (r) => store.loadData((r.result.data || []).filter((g) =>
                String(g.tags || '').split(/[;, ]+/).includes('appstore'))),
            failure: (r) => Ext.Msg.alert('Erreur', r.htmlStatus),
        });
        const show = (g) => {
            selected = g;
            win.down('#open').setDisabled(!g);
            if (!g) { return; }
            detail.setHtml('<i class="fa fa-spinner fa-spin"></i>');
            Proxmox.Utils.API2Request({
                url: `/nodes/${g.node}/${g.type}/${g.vmid}/config`,
                method: 'GET',
                success: (r) => {
                    let desc = r.result.data.description || '';
                    let i = desc.indexOf(ACCESS_HEAD);
                    let md = i >= 0 ? desc.slice(i) : "_Pas d'accès enregistré dans les Notes._";
                    detail.setHtml(`<h3 style="margin-top:0">${enc(g.type === 'lxc' ? 'CT' : 'VM')} ${enc(g.vmid)} · ${enc(g.name)}</h3>`
                        + `<div class="pmx-md">${Proxmox.Markdown.parse(md)}</div>`);
                },
                failure: (r) => detail.setHtml(enc(r.htmlStatus)),
            });
        };
        let win = Ext.create('Ext.window.Window', {
            title: 'Mes installations',
            width: Math.min(1000, window.innerWidth - 40),
            height: Math.min(560, window.innerHeight - 40),
            modal: true,
            layout: { type: 'hbox', align: 'stretch' },
            items: [
                {
                    xtype: 'grid',
                    width: 380,
                    store: store,
                    emptyText: 'Aucune VM / aucun CT installé depuis l’App Store pour l’instant.',
                    columns: [
                        { text: 'ID', dataIndex: 'vmid', width: 60 },
                        { text: 'Nom', dataIndex: 'name', flex: 1 },
                        { text: 'Type', dataIndex: 'type', width: 55, renderer: (v) => (v === 'lxc' ? 'CT' : 'VM') },
                        { text: 'État', dataIndex: 'status', width: 80,
                          renderer: (v) => `<i class="fa fa-circle" style="color:${v === 'running' ? '#2a2' : '#999'}"></i> ${enc(v)}` },
                    ],
                    listeners: {
                        selectionchange: (sm, sel) => show(sel.length ? sel[0].data : null),
                        itemdblclick: () => win.down('#open').handler(),
                    },
                },
                detail,
            ],
            tbar: [
                { text: 'Rafraîchir', iconCls: 'fa fa-refresh', handler: load },
                {
                    text: 'Carnet complet (console)',
                    iconCls: 'fa fa-terminal',
                    disabled: !isRoot(),
                    tooltip: 'Copie de référence gardée par root sur l’hôte (/var/lib/pve-appstore/vault)',
                    handler: () => openConsole(nodename, 'Carnet des installations', ['list']),
                },
                '->',
                {
                    itemId: 'open',
                    text: 'Ouvrir la VM / le CT',
                    iconCls: 'fa fa-external-link',
                    disabled: true,
                    handler: () => {
                        if (!selected) { return; }
                        let ws = Ext.ComponentQuery.query('pveStdWorkspace')[0];
                        win.close();
                        if (ws) { ws.selectById(`${selected.type}/${selected.vmid}`); }
                    },
                },
            ],
        });
        win.show();
        load();
    }

    Ext.define('PVE.appstore.Panel', {
        extend: 'Ext.panel.Panel',
        alias: 'widget.pveAppStorePanel',
        layout: 'border',
        border: false,

        initComponent: function () {
            let me = this;
            let nodename = me.nodename;

            me.appStore = Ext.create('Ext.data.Store', {
                fields: ['key', 'name', 'description', 'type', 'source', 'logo', 'categories', 'quick'],
                sorters: [{ property: 'name', direction: 'ASC', transform: (v) => (v || '').toLowerCase() }],
            });
            me.catStore = Ext.create('Ext.data.Store', { fields: ['name', 'count', 'icon'] });

            let state = { cat: null, type: 'all', text: '' };

            const applyFilters = () => {
                let text = state.text.toLowerCase();
                me.appStore.clearFilter(true);
                me.appStore.filterBy((rec) => {
                    let d = rec.data;
                    if (state.cat === '__local') {
                        if (d.source !== 'local') return false;
                    } else if (state.cat && !(d.categories || []).includes(state.cat)) {
                        return false;
                    }
                    if (state.type !== 'all' && d.type !== state.type) return false;
                    if (text && !(`${d.name} ${d.description} ${d.key}`.toLowerCase().includes(text))) return false;
                    return true;
                });
                me.down('#count').setText(`${me.appStore.getCount()} app(s)`);
            };

            me.loadCatalog = function () {
                me.setLoading('Chargement du catalogue…');
                Ext.Ajax.request({
                    url: `${CATALOG_URL}?_dc=${Date.now()}`,
                    method: 'GET',
                    success: (resp) => {
                        me.setLoading(false);
                        let cat;
                        try {
                            cat = Ext.decode(resp.responseText);
                        } catch (e) {
                            Ext.Msg.alert(gettext('Error'), 'Catalogue illisible.');
                            return;
                        }
                        me.catalog = cat;
                        me.byKey = {};
                        cat.apps.forEach((a) => { me.byKey[a.key] = a; });
                        me.appStore.loadData(cat.apps);
                        let counts = {};
                        cat.apps.forEach((a) => (a.categories || []).forEach((c) => { counts[c] = (counts[c] || 0) + 1; }));
                        let rows = [{ name: '__all', count: cat.apps.length, icon: 'fa-th' }];
                        let nLocal = cat.apps.filter((a) => a.source === 'local').length;
                        if (nLocal) rows.push({ name: '__local', count: nLocal, icon: 'fa-user' });
                        delete counts['Mes scripts']; // déjà couvert par l'entrée « Mes scripts » ci-dessus
                        (cat.categories || []).forEach((c) => {
                            if (counts[c.name]) rows.push({ name: c.name, count: counts[c.name] });
                            delete counts[c.name];
                        });
                        Object.keys(counts).sort().forEach((c) => rows.push({ name: c, count: counts[c] }));
                        me.catStore.loadData(rows);
                        let d = new Date(cat.generated * 1000);
                        me.down('#synced').setText(`Catalogue du ${Ext.Date.format(d, 'd/m/Y H:i')}`);
                        applyFilters();
                    },
                    failure: (resp) => {
                        me.setLoading(false);
                        if (resp.status === 404) {
                            me.down('#synced').setText('Catalogue absent : clique sur Synchroniser');
                        } else {
                            Ext.Msg.alert(gettext('Error'), `Catalogue indisponible (${resp.status}).`);
                        }
                    },
                });
            };

            Ext.apply(me, {
                items: [
                    {
                        xtype: 'grid',
                        region: 'west',
                        width: 250,
                        split: true,
                        store: me.catStore,
                        hideHeaders: true,
                        border: false,
                        columns: [
                            {
                                dataIndex: 'name',
                                flex: 1,
                                renderer: (v, m, rec) => {
                                    let label = v === '__all' ? 'Toutes les apps' : v === '__local' ? 'Mes scripts' : v;
                                    let icon = rec.data.icon ? `<i class="fa fa-fw ${rec.data.icon}"></i> ` : '';
                                    return `${icon}${enc(label)}`;
                                },
                            },
                            { dataIndex: 'count', width: 50, align: 'right' },
                        ],
                        listeners: {
                            selectionchange: (sm, sel) => {
                                let n = sel.length ? sel[0].data.name : '__all';
                                state.cat = n === '__all' ? null : n;
                                applyFilters();
                            },
                        },
                    },
                    {
                        xtype: 'panel',
                        region: 'center',
                        border: false,
                        scrollable: true,
                        tbar: [
                            {
                                xtype: 'textfield',
                                emptyText: 'Rechercher une app…',
                                width: 260,
                                triggers: { clear: { cls: 'pmx-clear-trigger', handler: function () { this.setValue(''); } } },
                                listeners: {
                                    change: { buffer: 250, fn: (f, v) => { state.text = v || ''; applyFilters(); } },
                                },
                            },
                            {
                                xtype: 'combobox',
                                editable: false,
                                width: 170,
                                value: 'all',
                                store: [['all', 'Tous les types']].concat(Object.keys(TYPE_LABELS).map((k) => [k, TYPE_LABELS[k]])),
                                listeners: { change: (f, v) => { state.type = v; applyFilters(); } },
                            },
                            { xtype: 'tbtext', itemId: 'count', text: '' },
                            '->',
                            { xtype: 'tbtext', itemId: 'synced', text: '' },
                            {
                                text: 'Mes installations',
                                iconCls: 'fa fa-key',
                                tooltip: 'URL et identifiants des VM / CT installés depuis l’App Store',
                                handler: () => openInstalls(nodename),
                            },
                            {
                                text: 'Synchroniser',
                                iconCls: 'fa fa-refresh',
                                disabled: !isRoot(),
                                tooltip: 'Récupère le catalogue community-scripts.org et relit tes scripts locaux',
                                handler: () => openConsole(nodename, 'Synchronisation du catalogue', ['sync'], () => me.loadCatalog()),
                            },
                        ],
                        items: [
                            {
                                xtype: 'dataview',
                                store: me.appStore,
                                itemSelector: 'div.pas-card',
                                cls: 'pas-cards',
                                emptyText: '<div style="padding:20px;opacity:.7">Aucune app.</div>',
                                tpl: new Ext.XTemplate(
                                    '<tpl for=".">',
                                    '<div class="pas-card" title="{name:htmlEncode}">',
                                    '<div class="pas-head">',
                                    '<tpl if="this.okLogo(logo)"><img class="pas-logo" loading="lazy" src="{logo:htmlEncode}" onerror="this.style.visibility=\'hidden\'">',
                                    '<tpl else><i class="fa fa-cube pas-logo-ph"></i></tpl>',
                                    '<div><div class="pas-name">{name:htmlEncode}</div>',
                                    '<div class="pas-badges"><span class="pas-badge {source}">{[this.typeLabel(values.type)]}</span>',
                                    '<tpl if="quick"><span class="pas-badge" title="Installation rapide disponible"><i class="fa fa-bolt"></i></span></tpl>',
                                    '</div></div></div>',
                                    '<div class="pas-desc">{description:htmlEncode}</div>',
                                    '</div>',
                                    '</tpl>',
                                    {
                                        okLogo: (l) => /^https?:\/\//.test(l || ''),
                                        typeLabel: (t) => enc(TYPE_LABELS[t] || t),
                                    },
                                ),
                                listeners: {
                                    itemclick: (v, rec) => openDetail(me.byKey[rec.data.key], nodename),
                                },
                            },
                        ],
                    },
                ],
                listeners: {
                    activate: () => { if (!me.catalog) me.loadCatalog(); },
                },
            });

            me.callParent();
        },
    });

    // ------------------------------------------- ajout de l'onglet au nœud
    Ext.define('PVE.appstore.NodeConfigHook', {
        override: 'PVE.panel.Config',
        initComponent: function () {
            let me = this;
            try {
                let caps = Ext.state.Manager.get('GuiCap') || { nodes: {} };
                if (Ext.getClassName(me) === 'PVE.node.Config' && Array.isArray(me.items) && caps.nodes['Sys.Console'] &&
                    !me.items.some((i) => i && i.itemId === 'appstore')) {
                    let idx = me.items.findIndex((i) => i && i.itemId === 'jsconsole');
                    me.items.splice(idx >= 0 ? idx + 1 : me.items.length, 0, {
                        xtype: 'pveAppStorePanel',
                        title: 'App Store',
                        iconCls: 'fa fa-th-large',
                        itemId: 'appstore',
                        nodename: me.pveSelNode.data.node,
                    });
                }
            } catch (e) {
                console.error('pve-appstore', e);
            }
            me.callParent(arguments);
        },
    });
})();
