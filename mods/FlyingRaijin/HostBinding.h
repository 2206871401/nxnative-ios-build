/* Reused validated original DmIOS host registry and passive input binding. */
static uint64_t frNow(void) {
    struct timespec ts;clock_gettime(CLOCK_MONOTONIC,&ts);
    return (uint64_t)ts.tv_sec*UINT64_C(1000000000)+(uint64_t)ts.tv_nsec;
}
static uintptr_t frPtr(const void *p,size_t off) {uintptr_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static uint32_t frU32(const void *p,size_t off) {uint32_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static uint16_t frU16(const void *p,size_t off) {uint16_t v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static float frFloat(const void *p,size_t off) {float v;memcpy(&v,(const uint8_t *)p+off,sizeof v);return v;}
static bool frInside(uintptr_t p,size_t n,FRRange r) {return p>=r.lo && p<=r.hi && n<=r.hi-p;}
static bool frMapped(uintptr_t p,size_t n,vm_prot_t need) {
    if(!p || n>UINTPTR_MAX-p)return false;
    vm_address_t start=p;vm_size_t bytes=0;
    vm_region_basic_info_data_64_t info;mach_msg_type_number_t count=VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object=MACH_PORT_NULL;
    kern_return_t rc=vm_region_64(mach_task_self(),&start,&bytes,VM_REGION_BASIC_INFO_64,
                                (vm_region_info_t)&info,&count,&object);
    if(object!=MACH_PORT_NULL)mach_port_deallocate(mach_task_self(),object);
    return rc==KERN_SUCCESS && start<=p && p-start<=bytes && n<=bytes-(p-start)
        && (info.protection&need)==need;
}

static NSString *frBoot;
static void frSetup(void) {
    (void)FR_HOST_UUID;(void)FR_SIG_HOST_MODULE_OF;(void)FR_SIG_HOST_FILL;
    const struct mach_header_64 *header=(const void *)_dyld_get_image_header(0);
    intptr_t slide=_dyld_get_image_vmaddr_slide(0);
    if (!header || header->magic!=MH_MAGIC_64 || header->cputype!=CPU_TYPE_ARM64
        || header->filetype!=MH_EXECUTE || header->ncmds>4096 || header->sizeofcmds>1024*1024) {
        frBoot=@"REFUSED: unsupported executable";return;
    }
    uintptr_t cheatsKeys=0;
    FRRange code={0};uintptr_t linkedit=0;
    const struct symtab_command *symbols=NULL;
    const uint8_t *at=(const void *)(header+1),*end=at+header->sizeofcmds;
    for(uint32_t i=0;i<header->ncmds;i++) {
        if ((size_t)(end-at)<sizeof(struct load_command))goto malformed;
        const struct load_command *lc=(const void *)at;
        if (lc->cmdsize<8 || lc->cmdsize>(size_t)(end-at))goto malformed;
        if (lc->cmd==LC_SYMTAB && lc->cmdsize==sizeof(struct symtab_command))symbols=(const void *)at;
        if (lc->cmd==LC_SEGMENT_64) {
            if(lc->cmdsize<sizeof(struct segment_command_64))goto malformed;
            const struct segment_command_64 *seg=(const void *)at;
            if(sizeof *seg+(uint64_t)seg->nsects*sizeof(struct section_64)>lc->cmdsize)goto malformed;
            if(!strncmp(seg->segname,"__LINKEDIT",16))linkedit=(uintptr_t)(seg->vmaddr+(uint64_t)slide-seg->fileoff);
            const struct section_64 *s=(const void *)(seg+1);
            for(uint32_t j=0;j<seg->nsects;j++) {
                uintptr_t lo=(uintptr_t)(s[j].addr+(uint64_t)slide);
                if(s[j].size>UINTPTR_MAX-lo)goto malformed;
                FRRange r={lo,lo+(uintptr_t)s[j].size};
                if(!strncmp(seg->segname,"__TEXT",16) && !strncmp(s[j].sectname,"__text",16))code=r;
            }
        }
        at+=lc->cmdsize;
    }
    if(!symbols || !linkedit || !code.lo) {
        frBoot=@"REFUSED: native host layout mismatch";return;
    }
    if(symbols->nsyms>1000000 || symbols->strsize>128*1024*1024u)goto malformed;
    const struct nlist_64 *ns=(const void *)(linkedit+symbols->symoff);
    const char *st=(const void *)(linkedit+symbols->stroff);
    if(!frMapped((uintptr_t)ns,(size_t)symbols->nsyms*sizeof *ns,VM_PROT_READ)
        || !frMapped((uintptr_t)st,symbols->strsize,VM_PROT_READ))goto malformed;
    for(uint32_t i=0;i<symbols->nsyms;i++) {
        uint32_t strx=ns[i].n_un.n_strx;
        if(!strx || strx>=symbols->strsize || (ns[i].n_type&N_STAB) || (ns[i].n_type&N_TYPE)!=N_SECT)continue;
        const char *s=st+strx;size_t left=symbols->strsize-strx;
        if(left>=7 && !memcmp(s,"_g_mod",7))frModuleArray=(void *)(uintptr_t)(ns[i].n_value+(uint64_t)slide);
        if(left>=8 && !memcmp(s,"_g_nmod",8))frModuleCount=(int *)(uintptr_t)(ns[i].n_value+(uint64_t)slide);
        if(left>=16 && !memcmp(s,"_dm_cheats_keys",16))cheatsKeys=(uintptr_t)(ns[i].n_value+(uint64_t)slide);
    }
    if(!frMapped((uintptr_t)frModuleArray,sizeof(void *),VM_PROT_READ)
        || !frMapped((uintptr_t)frModuleCount,4,VM_PROT_READ)) {
        frBoot=@"REFUSED: module registry symbols unavailable";return;
    }
    if(!frInside(cheatsKeys,4,code) || !frMapped(cheatsKeys,4,VM_PROT_READ|VM_PROT_EXECUTE)) {
        frBoot=@"REFUSED: host dm_cheats_keys symbol unavailable";return;
    }
    frCheatsKeys=(uint64_t (*)(void))cheatsKeys;
    frBoot=@"Host held buttons bound via upstream dm_cheats_keys(). Passive reads; no extra Npad sampling or latch consumption. Awaiting continuous Player post slot 69; chain compatible CombatRush/ForwardSlide after install.";
    return;
malformed:
    frBoot=@"REFUSED: malformed or incompatible Mach-O metadata";
}

