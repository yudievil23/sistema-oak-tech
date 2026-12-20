-- ============================================================================
-- 009_rpcs_transacionais.sql — Sistema OAK TECH
-- Finalidade: operações que precisam ser atômicas (tudo ou nada):
--   oak_finalizar_venda            venda no caixa/catálogo/ordem, com baixa
--                                  de estoque, pagamentos e fiado
--   oak_cancelar_venda             cancelamento com senha de operações e
--                                  devolução de estoque (venda nunca apaga)
--   oak_registrar_pagamento_fiado  recebimento de fiado sem passar do saldo
--   oak_enviar_ordem_ao_caixa      ordem de serviço vira venda aguardando
--                                  pagamento (sem duplicar)
--   oak_receber_pagamento_venda    recebe o pagamento da venda aguardando
--                                  (fluxo da ordem enviada ao caixa)
--   oak_fechar_caixa               conferência e fechamento da sessão
-- Pré-requisitos: 001 a 007.
-- Todas SECURITY DEFINER, exigem perfil OAK, search_path fixo e execute só
-- para authenticated (anon/public sem acesso). Totais, custo histórico e
-- lucro são calculados no servidor, nunca confiando no cliente.
-- Idempotente (create or replace).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- oak_finalizar_venda
-- p_itens:      [{"product_id": uuid|null, "quantidade": 1,
--                 "descricao": "...", "preco_unitario": 0.00,
--                 "custo_unitario": 0.00}, ...]
--               product_id nulo = item avulso (exige descricao e
--               preco_unitario). Com product_id, preço vem do cadastro,
--               salvo preco_unitario explícito no item (preço negociado);
--               o custo é SEMPRE o custo atual do cadastro (histórico).
--               Produto tipo 'servico' não baixa estoque.
-- p_pagamentos: [{"forma": "dinheiro|credito|debito|pix|crediario|bemol|
--                 fiado", "valor": 0.00, "parcelas": 1}, ...]
--               A soma precisa fechar com o total (tolerância de 1 centavo).
-- p_fiado:      {"vencimento": "2026-12-31"} (opcional; só usado se houver
--               pagamento na forma fiado, que exige cliente).
-- Vincula a sessão de caixa aberta mais recente, se existir. Se vier
-- p_catalog_cart_id, o carrinho é marcado 'convertido' (e não pode ser
-- convertido duas vezes). Retorna {sale_id, numero, total, custo_total,
-- lucro_bruto}.
-- ----------------------------------------------------------------------------
create or replace function public.oak_finalizar_venda(
  p_itens jsonb,
  p_pagamentos jsonb,
  p_customer_id uuid default null,
  p_desconto numeric default 0,
  p_origem text default 'caixa',
  p_catalog_cart_id uuid default null,
  p_service_order_id uuid default null,
  p_fiado jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_item           jsonb;
  v_produto        public.oak_products%rowtype;
  v_product_id     uuid;
  v_quantidade     integer;
  v_preco          numeric(12,2);
  v_custo          numeric(12,2);
  v_descricao      text;
  v_processados    jsonb := '[]'::jsonb;
  v_reservado      jsonb := '{}'::jsonb;
  v_ja_reservado   integer;
  v_subtotal       numeric(12,2) := 0;
  v_custo_total    numeric(12,2) := 0;
  v_desconto       numeric(12,2) := coalesce(p_desconto, 0);
  v_total          numeric(12,2);
  v_origem         text := coalesce(nullif(p_origem, ''), 'caixa');
  v_pagamento      record;
  v_soma_pagamentos numeric(12,2) := 0;
  v_soma_fiado     numeric(12,2) := 0;
  v_vencimento     date;
  v_cart           public.oak_catalog_carts%rowtype;
  v_ordem          public.oak_service_orders%rowtype;
  v_cash_session_id uuid;
  v_sale_id        uuid;
  v_numero         bigint;
  v_posterior      integer;
begin
  if not public.oak_tem_perfil() then
    raise exception 'Acesso negado: usuário sem perfil OAK TECH.'
      using errcode = '42501';
  end if;

  if p_itens is null or jsonb_typeof(p_itens) <> 'array'
     or jsonb_array_length(p_itens) = 0 then
    raise exception 'Venda sem itens.';
  end if;

  if v_desconto < 0 then
    raise exception 'Desconto não pode ser negativo.';
  end if;

  if v_origem not in ('caixa', 'catalogo', 'ordem_servico') then
    raise exception 'Origem inválida: %.', v_origem;
  end if;

  if p_customer_id is not null and not exists (
    select 1 from public.oak_customers where id = p_customer_id
  ) then
    raise exception 'Cliente não encontrado.';
  end if;

  -- Carrinho do catálogo: trava a linha e impede conversão duplicada.
  if p_catalog_cart_id is not null then
    select * into v_cart
    from public.oak_catalog_carts
    where id = p_catalog_cart_id
    for update;

    if not found then
      raise exception 'Carrinho do catálogo não encontrado.';
    end if;

    if v_cart.status not in ('aguardando', 'importado') then
      raise exception 'Carrinho % já está com status "%" e não pode ser convertido.',
        v_cart.codigo, v_cart.status;
    end if;

    if v_origem = 'caixa' then
      v_origem := 'catalogo';
    end if;
  end if;

  -- Ordem de serviço: se já foi enviada ao caixa, o pagamento é recebido
  -- naquela venda (oak_receber_pagamento_venda), sem criar outra.
  if p_service_order_id is not null then
    select * into v_ordem
    from public.oak_service_orders
    where id = p_service_order_id
    for update;

    if not found then
      raise exception 'Ordem de serviço não encontrada.';
    end if;

    if v_ordem.sale_id is not null then
      raise exception 'Ordem de serviço #% já foi enviada ao caixa. Receba o pagamento na venda existente.',
        v_ordem.numero;
    end if;

    if v_origem = 'caixa' then
      v_origem := 'ordem_servico';
    end if;
  end if;

  -- Itens em ordem fixa de product_id: lock ordenado evita que duas vendas
  -- simultâneas vendam a última unidade ou entrem em deadlock.
  for v_item in
    select item
    from jsonb_array_elements(p_itens) as item
    order by nullif(item ->> 'product_id', '') nulls last
  loop
    v_product_id := nullif(v_item ->> 'product_id', '')::uuid;
    v_quantidade := coalesce((v_item ->> 'quantidade')::integer, 0);

    if v_quantidade <= 0 then
      raise exception 'Quantidade inválida em item da venda.';
    end if;

    if v_product_id is not null then
      select * into v_produto
      from public.oak_products
      where id = v_product_id
      for update;

      if not found then
        raise exception 'Produto não encontrado na venda.';
      end if;

      if not v_produto.ativo then
        raise exception 'Produto "%" está inativo e não pode ser vendido.', v_produto.nome;
      end if;

      -- Estoque considera o que esta mesma venda já reservou do produto
      -- (mesmo produto em mais de um item).
      if v_produto.tipo <> 'servico' then
        v_ja_reservado := coalesce((v_reservado ->> v_product_id::text)::integer, 0);
        if v_produto.quantidade - v_ja_reservado < v_quantidade then
          raise exception 'Estoque insuficiente para "%": disponível %, solicitado %.',
            v_produto.nome,
            v_produto.quantidade - v_ja_reservado,
            v_quantidade;
        end if;
        v_reservado := jsonb_set(
          v_reservado,
          array[v_product_id::text],
          to_jsonb(v_ja_reservado + v_quantidade)
        );
      end if;

      v_descricao := coalesce(nullif(btrim(coalesce(v_item ->> 'descricao', '')), ''),
                              v_produto.nome);
      v_preco := coalesce(nullif(v_item ->> 'preco_unitario', '')::numeric,
                          v_produto.preco_venda);
      v_custo := v_produto.custo;
    else
      -- Item avulso: descrição e preço são obrigatórios.
      v_descricao := nullif(btrim(coalesce(v_item ->> 'descricao', '')), '');
      v_preco := nullif(v_item ->> 'preco_unitario', '')::numeric;
      v_custo := coalesce(nullif(v_item ->> 'custo_unitario', '')::numeric, 0);

      if v_descricao is null or v_preco is null then
        raise exception 'Item avulso precisa de descrição e preço.';
      end if;
    end if;

    if v_preco < 0 or v_custo < 0 then
      raise exception 'Preço/custo não pode ser negativo.';
    end if;

    v_subtotal := v_subtotal + (v_preco * v_quantidade);
    v_custo_total := v_custo_total + (v_custo * v_quantidade);

    v_processados := v_processados || jsonb_build_object(
      'product_id', v_product_id,
      'tipo', case when v_product_id is null then null else v_produto.tipo end,
      'descricao', v_descricao,
      'quantidade', v_quantidade,
      'preco_unitario', v_preco,
      'custo_unitario', v_custo,
      'subtotal', v_preco * v_quantidade
    );
  end loop;

  if v_desconto > v_subtotal then
    raise exception 'Desconto maior que o subtotal da venda.';
  end if;

  v_total := v_subtotal - v_desconto;

  -- Pagamentos: valida forma/valor/parcelas e o fechamento com o total.
  if p_pagamentos is not null and jsonb_typeof(p_pagamentos) <> 'array' then
    raise exception 'Pagamentos em formato inválido.';
  end if;

  for v_pagamento in
    select x.forma, x.valor, coalesce(x.parcelas, 1) as parcelas
    from jsonb_to_recordset(coalesce(p_pagamentos, '[]'::jsonb))
      as x(forma text, valor numeric, parcelas integer)
  loop
    if v_pagamento.forma not in ('dinheiro', 'credito', 'debito', 'pix',
                                 'crediario', 'bemol', 'fiado') then
      raise exception 'Forma de pagamento inválida: %.', coalesce(v_pagamento.forma, '(vazia)');
    end if;

    if v_pagamento.valor is null or v_pagamento.valor <= 0 then
      raise exception 'Valor de pagamento inválido.';
    end if;

    if v_pagamento.parcelas < 1 then
      raise exception 'Parcelas inválidas.';
    end if;

    v_soma_pagamentos := v_soma_pagamentos + v_pagamento.valor;
    if v_pagamento.forma = 'fiado' then
      v_soma_fiado := v_soma_fiado + v_pagamento.valor;
    end if;
  end loop;

  if abs(v_soma_pagamentos - v_total) > 0.01 then
    raise exception 'Pagamentos (R$ %) não fecham com o total da venda (R$ %).',
      v_soma_pagamentos, v_total;
  end if;

  if v_soma_fiado > 0 and p_customer_id is null then
    raise exception 'Venda no fiado exige cliente identificado.';
  end if;

  if p_fiado is not null and nullif(p_fiado ->> 'vencimento', '') is not null then
    v_vencimento := (p_fiado ->> 'vencimento')::date;
  end if;

  -- Sessão de caixa aberta mais recente, se houver.
  select id into v_cash_session_id
  from public.oak_cash_sessions
  where status = 'aberto'
  order by aberto_em desc
  limit 1;

  insert into public.oak_sales (
    customer_id, cash_session_id, status, subtotal, desconto, total,
    custo_total, lucro_bruto, origem, catalog_cart_id, service_order_id,
    vendedor
  ) values (
    p_customer_id, v_cash_session_id, 'concluida', v_subtotal, v_desconto,
    v_total, v_custo_total, v_total - v_custo_total, v_origem,
    p_catalog_cart_id, p_service_order_id, auth.uid()
  )
  returning id, numero into v_sale_id, v_numero;

  insert into public.oak_sale_items (
    sale_id, product_id, descricao, quantidade, preco_unitario,
    custo_unitario, subtotal
  )
  select
    v_sale_id,
    nullif(item ->> 'product_id', '')::uuid,
    item ->> 'descricao',
    (item ->> 'quantidade')::integer,
    (item ->> 'preco_unitario')::numeric,
    (item ->> 'custo_unitario')::numeric,
    (item ->> 'subtotal')::numeric
  from jsonb_array_elements(v_processados) as item;

  -- Baixa de estoque + histórico, item a item (serviço não baixa).
  for v_item in
    select item from jsonb_array_elements(v_processados) as item
  loop
    v_product_id := nullif(v_item ->> 'product_id', '')::uuid;
    v_quantidade := (v_item ->> 'quantidade')::integer;

    if v_product_id is not null and coalesce(v_item ->> 'tipo', '') <> 'servico' then
      update public.oak_products
      set quantidade = quantidade - v_quantidade
      where id = v_product_id
      returning quantidade into v_posterior;

      insert into public.oak_stock_movements (
        product_id, tipo, quantidade, quantidade_anterior,
        quantidade_posterior, custo_unitario, referencia_tipo,
        referencia_id, responsavel
      ) values (
        v_product_id, 'venda', v_quantidade, v_posterior + v_quantidade,
        v_posterior, (v_item ->> 'custo_unitario')::numeric, 'venda',
        v_sale_id, auth.uid()
      );
    end if;
  end loop;

  -- recebido = false para fiado/crediário (ainda não entrou).
  insert into public.oak_sale_payments (sale_id, forma, valor, parcelas, recebido)
  select
    v_sale_id,
    x.forma,
    x.valor,
    coalesce(x.parcelas, 1),
    x.forma not in ('fiado', 'crediario')
  from jsonb_to_recordset(coalesce(p_pagamentos, '[]'::jsonb))
    as x(forma text, valor numeric, parcelas integer);

  if v_soma_fiado > 0 then
    insert into public.oak_fiado_debts (
      sale_id, customer_id, valor_total, vencimento, status
    ) values (
      v_sale_id, p_customer_id, v_soma_fiado, v_vencimento, 'aberto'
    );
  end if;

  if p_catalog_cart_id is not null then
    update public.oak_catalog_carts
    set status = 'convertido'
    where id = p_catalog_cart_id;
  end if;

  if p_service_order_id is not null then
    update public.oak_service_orders
    set sale_id = v_sale_id
    where id = p_service_order_id;
  end if;

  return jsonb_build_object(
    'sale_id', v_sale_id,
    'numero', v_numero,
    'total', v_total,
    'custo_total', v_custo_total,
    'lucro_bruto', v_total - v_custo_total
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- oak_cancelar_venda: exige perfil + senha de operações. A venda precisa
-- estar 'concluida'; é marcada 'cancelada' (nunca apagada), o estoque volta
-- com movimento 'cancelamento' e o fiado em aberto/parcial é cancelado
-- (fiado já pago não é mexido). Retorna {ok, sale_id, numero}.
-- ----------------------------------------------------------------------------
create or replace function public.oak_cancelar_venda(
  p_sale_id uuid,
  p_motivo text,
  p_senha_operacoes text
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_venda     public.oak_sales%rowtype;
  v_item      record;
  v_produto   public.oak_products%rowtype;
  v_posterior integer;
begin
  if not public.oak_tem_perfil() then
    raise exception 'Acesso negado: usuário sem perfil OAK TECH.'
      using errcode = '42501';
  end if;

  if not public.oak_verificar_senha_setor('operacoes', p_senha_operacoes) then
    raise exception 'Senha de operações incorreta ou ainda não definida.'
      using errcode = '42501';
  end if;

  select * into v_venda
  from public.oak_sales
  where id = p_sale_id
  for update;

  if not found then
    raise exception 'Venda não encontrada.';
  end if;

  if v_venda.status <> 'concluida' then
    raise exception 'Só venda concluída pode ser cancelada (status atual: %).',
      v_venda.status;
  end if;

  update public.oak_sales
  set status = 'cancelada',
      cancelada_em = now(),
      cancelada_por = auth.uid(),
      motivo_cancelamento = nullif(btrim(coalesce(p_motivo, '')), '')
  where id = p_sale_id;

  -- Devolve o estoque dos itens de produto (serviço não tinha baixado).
  for v_item in
    select i.product_id, i.quantidade, i.custo_unitario
    from public.oak_sale_items i
    where i.sale_id = p_sale_id
      and i.product_id is not null
    order by i.product_id
  loop
    select * into v_produto
    from public.oak_products
    where id = v_item.product_id
    for update;

    if found and v_produto.tipo <> 'servico' then
      update public.oak_products
      set quantidade = quantidade + v_item.quantidade
      where id = v_item.product_id
      returning quantidade into v_posterior;

      insert into public.oak_stock_movements (
        product_id, tipo, quantidade, quantidade_anterior,
        quantidade_posterior, custo_unitario, motivo, referencia_tipo,
        referencia_id, responsavel
      ) values (
        v_item.product_id, 'cancelamento', v_item.quantidade,
        v_posterior - v_item.quantidade, v_posterior,
        v_item.custo_unitario,
        nullif(btrim(coalesce(p_motivo, '')), ''),
        'venda', p_sale_id, auth.uid()
      );
    end if;
  end loop;

  update public.oak_fiado_debts
  set status = 'cancelado'
  where sale_id = p_sale_id
    and status in ('aberto', 'parcial');

  return jsonb_build_object(
    'ok', true,
    'sale_id', v_venda.id,
    'numero', v_venda.numero
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- oak_registrar_pagamento_fiado: recebe pagamento de uma dívida sem passar
-- do saldo, atualiza valor_pago/status e registra o recebimento.
-- p_forma: dinheiro, credito, debito, pix ou bemol.
-- Retorna {ok, debt_id, valor_pago, saldo, status}.
-- ----------------------------------------------------------------------------
create or replace function public.oak_registrar_pagamento_fiado(
  p_debt_id uuid,
  p_valor numeric,
  p_forma text
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_divida      public.oak_fiado_debts%rowtype;
  v_novo_pago   numeric(12,2);
  v_novo_status text;
begin
  if not public.oak_tem_perfil() then
    raise exception 'Acesso negado: usuário sem perfil OAK TECH.'
      using errcode = '42501';
  end if;

  if p_valor is null or p_valor <= 0 then
    raise exception 'Valor do pagamento precisa ser maior que zero.';
  end if;

  if coalesce(p_forma, '') not in ('dinheiro', 'credito', 'debito', 'pix', 'bemol') then
    raise exception 'Forma de pagamento inválida para fiado: %.',
      coalesce(p_forma, '(vazia)');
  end if;

  select * into v_divida
  from public.oak_fiado_debts
  where id = p_debt_id
  for update;

  if not found then
    raise exception 'Dívida de fiado não encontrada.';
  end if;

  if v_divida.status in ('pago', 'cancelado') then
    raise exception 'Fiado já está com status "%" e não aceita pagamento.',
      v_divida.status;
  end if;

  if p_valor > v_divida.saldo then
    raise exception 'Pagamento (R$ %) maior que o saldo do fiado (R$ %).',
      p_valor, v_divida.saldo;
  end if;

  v_novo_pago := v_divida.valor_pago + p_valor;
  v_novo_status := case
    when v_novo_pago >= v_divida.valor_total then 'pago'
    else 'parcial'
  end;

  update public.oak_fiado_debts
  set valor_pago = v_novo_pago,
      status = v_novo_status
  where id = p_debt_id;

  insert into public.oak_fiado_payments (debt_id, valor, forma, recebido_por)
  values (p_debt_id, p_valor, p_forma, auth.uid());

  return jsonb_build_object(
    'ok', true,
    'debt_id', p_debt_id,
    'valor_pago', v_novo_pago,
    'saldo', v_divida.valor_total - v_novo_pago,
    'status', v_novo_status
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- oak_enviar_ordem_ao_caixa: cria a venda da ordem de serviço com status
-- 'aguardando_pagamento' e SEM pagamentos (o pagamento é lançado no caixa
-- depois, via oak_receber_pagamento_venda). Um item só, com o total da
-- ordem e custo = custo_peca. Se a ordem já tiver venda, retorna a
-- existente sem duplicar. Não baixa estoque de peça aqui (a baixa
-- 'uso_ordem' é registrada ao lançar a peça na ordem).
-- Retorna {sale_id, numero_venda, total, status_venda, ja_existia}.
-- ----------------------------------------------------------------------------
create or replace function public.oak_enviar_ordem_ao_caixa(
  p_service_order_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_ordem           public.oak_service_orders%rowtype;
  v_venda           public.oak_sales%rowtype;
  v_cash_session_id uuid;
  v_sale_id         uuid;
  v_numero_venda    bigint;
begin
  if not public.oak_tem_perfil() then
    raise exception 'Acesso negado: usuário sem perfil OAK TECH.'
      using errcode = '42501';
  end if;

  select * into v_ordem
  from public.oak_service_orders
  where id = p_service_order_id
  for update;

  if not found then
    raise exception 'Ordem de serviço não encontrada.';
  end if;

  if v_ordem.sale_id is not null then
    select * into v_venda
    from public.oak_sales
    where id = v_ordem.sale_id;

    return jsonb_build_object(
      'sale_id', v_venda.id,
      'numero_venda', v_venda.numero,
      'total', v_venda.total,
      'status_venda', v_venda.status,
      'ja_existia', true
    );
  end if;

  if v_ordem.status = 'cancelada' then
    raise exception 'Ordem de serviço #% está cancelada.', v_ordem.numero;
  end if;

  if v_ordem.total <= 0 then
    raise exception 'Ordem de serviço #% está com total zerado.', v_ordem.numero;
  end if;

  select id into v_cash_session_id
  from public.oak_cash_sessions
  where status = 'aberto'
  order by aberto_em desc
  limit 1;

  insert into public.oak_sales (
    customer_id, cash_session_id, status, subtotal, desconto, total,
    custo_total, lucro_bruto, origem, service_order_id, vendedor
  ) values (
    v_ordem.customer_id, v_cash_session_id, 'aguardando_pagamento',
    v_ordem.total, 0, v_ordem.total, v_ordem.custo_peca,
    v_ordem.total - v_ordem.custo_peca, 'ordem_servico',
    v_ordem.id, auth.uid()
  )
  returning id, numero into v_sale_id, v_numero_venda;

  insert into public.oak_sale_items (
    sale_id, product_id, descricao, quantidade, preco_unitario,
    custo_unitario, subtotal
  ) values (
    v_sale_id,
    null,
    'Ordem de serviço #' || v_ordem.numero || ' — ' ||
      coalesce(nullif(btrim(coalesce(v_ordem.modelo, '')), ''),
               nullif(btrim(coalesce(v_ordem.marca, '')), ''),
               'aparelho'),
    1,
    v_ordem.total,
    v_ordem.custo_peca,
    v_ordem.total
  );

  update public.oak_service_orders
  set sale_id = v_sale_id
  where id = v_ordem.id;

  return jsonb_build_object(
    'sale_id', v_sale_id,
    'numero_venda', v_numero_venda,
    'total', v_ordem.total,
    'status_venda', 'aguardando_pagamento',
    'ja_existia', false
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- oak_receber_pagamento_venda: recebe o pagamento de uma venda
-- 'aguardando_pagamento' (ordem enviada ao caixa), de forma atômica:
-- valida o fechamento, lança pagamentos, cria fiado se houver, vincula a
-- sessão de caixa aberta (se a venda ainda não tiver) e conclui a venda.
-- p_desconto é desconto ADICIONAL aplicado neste recebimento.
-- p_pagamentos/p_fiado no mesmo formato de oak_finalizar_venda.
-- Retorna {sale_id, numero, total, status}.
-- ----------------------------------------------------------------------------
create or replace function public.oak_receber_pagamento_venda(
  p_sale_id uuid,
  p_pagamentos jsonb,
  p_desconto numeric default 0,
  p_fiado jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_venda           public.oak_sales%rowtype;
  v_desconto_extra  numeric(12,2) := coalesce(p_desconto, 0);
  v_novo_desconto   numeric(12,2);
  v_novo_total      numeric(12,2);
  v_pagamento       record;
  v_soma_pagamentos numeric(12,2) := 0;
  v_soma_fiado      numeric(12,2) := 0;
  v_vencimento      date;
  v_cash_session_id uuid;
begin
  if not public.oak_tem_perfil() then
    raise exception 'Acesso negado: usuário sem perfil OAK TECH.'
      using errcode = '42501';
  end if;

  if v_desconto_extra < 0 then
    raise exception 'Desconto não pode ser negativo.';
  end if;

  select * into v_venda
  from public.oak_sales
  where id = p_sale_id
  for update;

  if not found then
    raise exception 'Venda não encontrada.';
  end if;

  if v_venda.status <> 'aguardando_pagamento' then
    raise exception 'Venda #% não está aguardando pagamento (status atual: %).',
      v_venda.numero, v_venda.status;
  end if;

  v_novo_desconto := v_venda.desconto + v_desconto_extra;
  v_novo_total := v_venda.subtotal - v_novo_desconto;

  if v_novo_total < 0 then
    raise exception 'Desconto maior que o valor da venda.';
  end if;

  if p_pagamentos is not null and jsonb_typeof(p_pagamentos) <> 'array' then
    raise exception 'Pagamentos em formato inválido.';
  end if;

  for v_pagamento in
    select x.forma, x.valor, coalesce(x.parcelas, 1) as parcelas
    from jsonb_to_recordset(coalesce(p_pagamentos, '[]'::jsonb))
      as x(forma text, valor numeric, parcelas integer)
  loop
    if v_pagamento.forma not in ('dinheiro', 'credito', 'debito', 'pix',
                                 'crediario', 'bemol', 'fiado') then
      raise exception 'Forma de pagamento inválida: %.', coalesce(v_pagamento.forma, '(vazia)');
    end if;

    if v_pagamento.valor is null or v_pagamento.valor <= 0 then
      raise exception 'Valor de pagamento inválido.';
    end if;

    if v_pagamento.parcelas < 1 then
      raise exception 'Parcelas inválidas.';
    end if;

    v_soma_pagamentos := v_soma_pagamentos + v_pagamento.valor;
    if v_pagamento.forma = 'fiado' then
      v_soma_fiado := v_soma_fiado + v_pagamento.valor;
    end if;
  end loop;

  if abs(v_soma_pagamentos - v_novo_total) > 0.01 then
    raise exception 'Pagamentos (R$ %) não fecham com o total da venda (R$ %).',
      v_soma_pagamentos, v_novo_total;
  end if;

  if v_soma_fiado > 0 and v_venda.customer_id is null then
    raise exception 'Venda no fiado exige cliente identificado.';
  end if;

  if p_fiado is not null and nullif(p_fiado ->> 'vencimento', '') is not null then
    v_vencimento := (p_fiado ->> 'vencimento')::date;
  end if;

  v_cash_session_id := v_venda.cash_session_id;
  if v_cash_session_id is null then
    select id into v_cash_session_id
    from public.oak_cash_sessions
    where status = 'aberto'
    order by aberto_em desc
    limit 1;
  end if;

  insert into public.oak_sale_payments (sale_id, forma, valor, parcelas, recebido)
  select
    p_sale_id,
    x.forma,
    x.valor,
    coalesce(x.parcelas, 1),
    x.forma not in ('fiado', 'crediario')
  from jsonb_to_recordset(coalesce(p_pagamentos, '[]'::jsonb))
    as x(forma text, valor numeric, parcelas integer);

  if v_soma_fiado > 0 then
    insert into public.oak_fiado_debts (
      sale_id, customer_id, valor_total, vencimento, status
    ) values (
      p_sale_id, v_venda.customer_id, v_soma_fiado, v_vencimento, 'aberto'
    );
  end if;

  update public.oak_sales
  set status = 'concluida',
      desconto = v_novo_desconto,
      total = v_novo_total,
      lucro_bruto = v_novo_total - custo_total,
      cash_session_id = v_cash_session_id
  where id = p_sale_id;

  return jsonb_build_object(
    'sale_id', p_sale_id,
    'numero', v_venda.numero,
    'total', v_novo_total,
    'status', 'concluida'
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- oak_fechar_caixa: confere e fecha a sessão.
-- Esperado em dinheiro na gaveta =
--     valor de abertura
--   + vendas concluídas da sessão pagas em dinheiro
--   + fiado recebido em dinheiro durante a sessão (oak_fiado_payments não
--     tem sessão; entra pelo horário do recebimento)
--   + suprimentos e outras entradas da sessão
--   - sangrias e outras saídas da sessão
--   - despesas pagas em dinheiro da sessão (oak_expenses com
--     forma_pagamento = 'dinheiro'; o movimento tipo 'despesa' é espelho
--     e não entra de novo — ver arquivo 006)
-- Grava a conferência em oak_cash_counts, fecha a sessão com a diferença e
-- retorna o resumo, incluindo os totais por forma de pagamento.
-- ----------------------------------------------------------------------------
create or replace function public.oak_fechar_caixa(
  p_cash_session_id uuid,
  p_valor_contado numeric,
  p_observacoes text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_sessao              public.oak_cash_sessions%rowtype;
  v_vendas_dinheiro     numeric(12,2) := 0;
  v_fiado_dinheiro      numeric(12,2) := 0;
  v_entradas            numeric(12,2) := 0;
  v_saidas              numeric(12,2) := 0;
  v_despesas_dinheiro   numeric(12,2) := 0;
  v_esperado            numeric(12,2);
  v_diferenca           numeric(12,2);
  v_resumo_formas       jsonb;
  v_total_vendas        numeric(12,2) := 0;
  v_quantidade_vendas   integer := 0;
begin
  if not public.oak_tem_perfil() then
    raise exception 'Acesso negado: usuário sem perfil OAK TECH.'
      using errcode = '42501';
  end if;

  if p_valor_contado is null or p_valor_contado < 0 then
    raise exception 'Valor contado inválido.';
  end if;

  select * into v_sessao
  from public.oak_cash_sessions
  where id = p_cash_session_id
  for update;

  if not found then
    raise exception 'Sessão de caixa não encontrada.';
  end if;

  if v_sessao.status <> 'aberto' then
    raise exception 'Sessão de caixa já está fechada.';
  end if;

  select coalesce(sum(p.valor), 0) into v_vendas_dinheiro
  from public.oak_sale_payments p
  join public.oak_sales s on s.id = p.sale_id
  where s.cash_session_id = p_cash_session_id
    and s.status = 'concluida'
    and p.forma = 'dinheiro';

  select coalesce(sum(valor), 0) into v_fiado_dinheiro
  from public.oak_fiado_payments
  where forma = 'dinheiro'
    and criado_em >= v_sessao.aberto_em
    and criado_em <= now();

  select
    coalesce(sum(valor) filter (where tipo in ('suprimento', 'outra_entrada')), 0),
    coalesce(sum(valor) filter (where tipo in ('sangria', 'outra_saida')), 0)
  into v_entradas, v_saidas
  from public.oak_cash_movements
  where cash_session_id = p_cash_session_id;

  select coalesce(sum(valor), 0) into v_despesas_dinheiro
  from public.oak_expenses
  where cash_session_id = p_cash_session_id
    and forma_pagamento = 'dinheiro'
    and pago_em is not null;

  v_esperado := v_sessao.valor_abertura
              + v_vendas_dinheiro
              + v_fiado_dinheiro
              + v_entradas
              - v_saidas
              - v_despesas_dinheiro;
  v_diferenca := p_valor_contado - v_esperado;

  select
    coalesce(jsonb_agg(
      jsonb_build_object(
        'forma', r.forma,
        'total', r.total,
        'quantidade', r.quantidade
      ) order by r.forma
    ), '[]'::jsonb)
  into v_resumo_formas
  from (
    select p.forma, sum(p.valor) as total, count(*) as quantidade
    from public.oak_sale_payments p
    join public.oak_sales s on s.id = p.sale_id
    where s.cash_session_id = p_cash_session_id
      and s.status = 'concluida'
    group by p.forma
  ) r;

  select coalesce(sum(total), 0), count(*)
  into v_total_vendas, v_quantidade_vendas
  from public.oak_sales
  where cash_session_id = p_cash_session_id
    and status = 'concluida';

  insert into public.oak_cash_counts (
    cash_session_id, valor_contado, valor_esperado, contado_por
  ) values (
    p_cash_session_id, p_valor_contado, v_esperado, auth.uid()
  );

  update public.oak_cash_sessions
  set status = 'fechado',
      fechado_por = auth.uid(),
      fechado_em = now(),
      valor_esperado_dinheiro = v_esperado,
      valor_contado_dinheiro = p_valor_contado,
      diferenca = v_diferenca,
      observacoes = coalesce(
        nullif(btrim(coalesce(p_observacoes, '')), ''),
        observacoes
      )
  where id = p_cash_session_id;

  return jsonb_build_object(
    'cash_session_id', p_cash_session_id,
    'valor_abertura', v_sessao.valor_abertura,
    'vendas_dinheiro', v_vendas_dinheiro,
    'fiado_recebido_dinheiro', v_fiado_dinheiro,
    'entradas_caixa', v_entradas,
    'saidas_caixa', v_saidas,
    'despesas_dinheiro', v_despesas_dinheiro,
    'valor_esperado_dinheiro', v_esperado,
    'valor_contado_dinheiro', p_valor_contado,
    'diferenca', v_diferenca,
    'total_vendas', v_total_vendas,
    'quantidade_vendas', v_quantidade_vendas,
    'resumo_por_forma', v_resumo_formas
  );
end;
$$;

-- Execute só para authenticated (a checagem de perfil OAK é dentro de cada
-- função). anon e public ficam sem acesso às RPCs internas.
revoke all on function public.oak_finalizar_venda(jsonb, jsonb, uuid, numeric, text, uuid, uuid, jsonb)
  from public, anon;
revoke all on function public.oak_cancelar_venda(uuid, text, text)
  from public, anon;
revoke all on function public.oak_registrar_pagamento_fiado(uuid, numeric, text)
  from public, anon;
revoke all on function public.oak_enviar_ordem_ao_caixa(uuid)
  from public, anon;
revoke all on function public.oak_receber_pagamento_venda(uuid, jsonb, numeric, jsonb)
  from public, anon;
revoke all on function public.oak_fechar_caixa(uuid, numeric, text)
  from public, anon;

grant execute on function public.oak_finalizar_venda(jsonb, jsonb, uuid, numeric, text, uuid, uuid, jsonb)
  to authenticated;
grant execute on function public.oak_cancelar_venda(uuid, text, text)
  to authenticated;
grant execute on function public.oak_registrar_pagamento_fiado(uuid, numeric, text)
  to authenticated;
grant execute on function public.oak_enviar_ordem_ao_caixa(uuid)
  to authenticated;
grant execute on function public.oak_receber_pagamento_venda(uuid, jsonb, numeric, jsonb)
  to authenticated;
grant execute on function public.oak_fechar_caixa(uuid, numeric, text)
  to authenticated;
-- ============================================================================
-- 010_auditoria_realtime.sql — Sistema OAK TECH
-- Finalidade: trilha de auditoria das tabelas principais e Realtime nas
--             tabelas que as telas acompanham ao vivo.
-- Pré-requisitos: 001 a 007.
-- Acesso ao log: select só admin. Ninguém insere/edita/apaga via API; quem
-- grava é a trigger SECURITY DEFINER. oak_settings NUNCA é auditada (guarda
-- hashes de senha de setor).
-- Idempotente.
-- ============================================================================

create table if not exists public.oak_audit_logs (
  id          uuid primary key default gen_random_uuid(),
  tabela      text not null,
  registro_id text,
  acao        text not null check (acao in ('insert', 'update', 'delete')),
  dados_antes jsonb,
  dados_depois jsonb,
  usuario     uuid,
  criado_em   timestamptz not null default now()
);

create index if not exists oak_audit_logs_tabela_idx
  on public.oak_audit_logs (tabela, criado_em desc);
create index if not exists oak_audit_logs_registro_idx
  on public.oak_audit_logs (registro_id, criado_em desc);
create index if not exists oak_audit_logs_usuario_idx
  on public.oak_audit_logs (usuario, criado_em desc);

alter table public.oak_audit_logs enable row level security;

revoke all on public.oak_audit_logs from public, anon, authenticated;
grant select on public.oak_audit_logs to authenticated;

drop policy if exists oak_audit_logs_select on public.oak_audit_logs;
create policy oak_audit_logs_select
  on public.oak_audit_logs for select to authenticated
  using (public.oak_eh_admin());

-- (sem insert/update/delete para authenticated/anon de propósito)

-- ----------------------------------------------------------------------------
-- Função de trigger: grava antes/depois em jsonb e quem fez (auth.uid()).
-- registro_id usa a coluna id; em oak_profiles a chave é user_id.
-- ----------------------------------------------------------------------------
create or replace function public.oak_auditar()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_antes  jsonb;
  v_depois jsonb;
begin
  if tg_op = 'DELETE' then
    v_antes := to_jsonb(old);
    v_depois := null;
  elsif tg_op = 'UPDATE' then
    v_antes := to_jsonb(old);
    v_depois := to_jsonb(new);
  else
    v_antes := null;
    v_depois := to_jsonb(new);
  end if;

  insert into public.oak_audit_logs (
    tabela, registro_id, acao, dados_antes, dados_depois, usuario
  ) values (
    tg_table_name,
    coalesce(v_depois ->> 'id', v_depois ->> 'user_id',
             v_antes ->> 'id', v_antes ->> 'user_id'),
    lower(tg_op),
    v_antes,
    v_depois,
    auth.uid()
  );

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

revoke all on function public.oak_auditar() from public, anon, authenticated;

-- Triggers de auditoria nas tabelas principais.
drop trigger if exists oak_audit_oak_products on public.oak_products;
create trigger oak_audit_oak_products
  after insert or update or delete on public.oak_products
  for each row execute function public.oak_auditar();

drop trigger if exists oak_audit_oak_sales on public.oak_sales;
create trigger oak_audit_oak_sales
  after insert or update or delete on public.oak_sales
  for each row execute function public.oak_auditar();

drop trigger if exists oak_audit_oak_service_orders on public.oak_service_orders;
create trigger oak_audit_oak_service_orders
  after insert or update or delete on public.oak_service_orders
  for each row execute function public.oak_auditar();

drop trigger if exists oak_audit_oak_cash_sessions on public.oak_cash_sessions;
create trigger oak_audit_oak_cash_sessions
  after insert or update or delete on public.oak_cash_sessions
  for each row execute function public.oak_auditar();

drop trigger if exists oak_audit_oak_cash_movements on public.oak_cash_movements;
create trigger oak_audit_oak_cash_movements
  after insert or update or delete on public.oak_cash_movements
  for each row execute function public.oak_auditar();

drop trigger if exists oak_audit_oak_expenses on public.oak_expenses;
create trigger oak_audit_oak_expenses
  after insert or update or delete on public.oak_expenses
  for each row execute function public.oak_auditar();

drop trigger if exists oak_audit_oak_customers on public.oak_customers;
create trigger oak_audit_oak_customers
  after insert or update or delete on public.oak_customers
  for each row execute function public.oak_auditar();

drop trigger if exists oak_audit_oak_profiles on public.oak_profiles;
create trigger oak_audit_oak_profiles
  after insert or update or delete on public.oak_profiles
  for each row execute function public.oak_auditar();

-- ----------------------------------------------------------------------------
-- Realtime: adiciona as tabelas oak_ à publication supabase_realtime, sem
-- duplicar se já estiverem lá e sem tocar nas tabelas dos outros sistemas.
-- A RLS continua valendo: só recebe evento quem tem perfil OAK.
-- ----------------------------------------------------------------------------
do $$
declare
  v_tabela text;
begin
  if not exists (
    select 1 from pg_publication where pubname = 'supabase_realtime'
  ) then
    raise notice 'Publication supabase_realtime não existe neste banco; Realtime não configurado.';
  else
  foreach v_tabela in array array[
    'oak_products',
    'oak_sales',
    'oak_service_orders',
    'oak_catalog_carts',
    'oak_cash_sessions',
    'oak_stock_movements'
  ]
  loop
    if not exists (
      select 1
      from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = v_tabela
    ) then
      execute format(
        'alter publication supabase_realtime add table public.%I',
        v_tabela
      );
    end if;
  end loop;
  end if;
end;
$$;

comment on table public.oak_audit_logs is
  'OAK TECH: trilha de auditoria (select só admin; gravação só via trigger).';

-- ============================================================================
-- PRIMEIRO ADMIN — passo manual, uma única vez (nenhuma senha neste arquivo)
-- ============================================================================
-- 1. No painel do Supabase, em Authentication > Users, crie o usuário do
--    dono da loja (e-mail e senha digitados direto no painel, nunca em
--    arquivo, código ou chat).
-- 2. Copie o UUID desse usuário e rode no SQL Editor, trocando os valores:
--
--      insert into public.oak_profiles (user_id, nome, papel)
--      values ('<UUID_DO_USUARIO_CRIADO_NO_AUTH>', '<Nome do dono>', 'admin')
--      on conflict (user_id) do update
--        set nome = excluded.nome, papel = 'admin', ativo = true;
--
--    (Esse insert direto passa porque o SQL Editor roda fora da RLS da API.
--    Pela API, insert em oak_profiles é só para quem já é admin.)
-- 3. Entre no sistema com esse usuário e defina as senhas de setor pela
--    tela de configurações (RPC oak_definir_senha_setor: financeiro,
--    configuracoes e operacoes). Até definir, os setores ficam trancados.
-- 4. Os demais usuários da equipe são criados no Auth e ganham perfil
--    (vendedor/tecnico) pela tela do sistema ou pelo mesmo insert acima.
--    Usuário autenticado sem perfil OAK — incluindo o de outro sistema
--    neste projeto compartilhado — não acessa nenhum dado da loja.
-- ============================================================================
