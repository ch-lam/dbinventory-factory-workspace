-- V__008 : le domaine NIS2 CRYPTO s'appelle « Encryption » (retour du responsable, #12/#13).
-- ref_nis2_domain.title vient de V__003, qui reste intact ; pas de page d'edition.
set serveroutput on
whenever sqlerror exit failure rollback

declare
   l_rows pls_integer;
begin
   update ref_nis2_domain
      set title = 'Encryption'
    where nis2_domain_code = 'CRYPTO'
      and title = 'Cryptography';
   l_rows := sql%rowcount;
   if l_rows <> 1 then
      raise_application_error( -20008,
         'V__008: 1 ligne attendue pour CRYPTO / Cryptography, ' || l_rows || ' trouvee(s)' );
   end if;
end;
/
commit;
